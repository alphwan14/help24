import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../config/auth_methods.dart';
import '../providers/app_provider.dart';
import '../services/profile_snapshot_cache.dart';
import '../services/profile_warmup.dart';
import '../theme/app_icons.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../config/app_urls.dart';
import '../providers/auth_provider.dart';
import '../services/agent_code_service.dart';
import '../services/auth_service.dart';
import '../services/email_verification_cooldown.dart';
import '../services/storage_service.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/auth_error_mapper.dart';
import '../utils/external_links.dart';
import '../utils/kenyan_phone.dart';
import '../utils/name_validator.dart';
import '../widgets/primitives.dart';
import '../widgets/auth/otp_input.dart';
import '../widgets/auth/phone_number_field.dart';
import '../widgets/google_logo.dart';
import '../providers/connectivity_provider.dart';
import '../services/sign_back_in.dart';

/// Steps in the onboarding flow.
///
/// WHY `emailIdentify` EXISTS — THE SIGN-IN / SIGN-UP CONFUSION
/// -----------------------------------------------------------
/// The previous screen opened on a "Sign In | Sign Up" segmented toggle and
/// repeated the same choice as a link underneath it. That asks the user a
/// question they cannot reliably answer: *"do I already have a Help24
/// account?"* — six months after signing up, on a shared phone, having also
/// once used the Google button, most people genuinely do not know. Choosing
/// wrong produced a dead end in both directions: "No account found with this
/// email. Sign up instead?" (a question with no button) or "This email is
/// already registered. Try signing in instead." (retype everything).
///
/// So Help24 no longer asks. The user types their email ONCE, and the app
/// works out which door they are standing at — the pattern Google, Stripe,
/// Slack and Notion all converged on. The toggle is gone entirely.
///
/// WHY `addPassword` EXISTS — THE GOOGLE → EMAIL DEAD END
/// -----------------------------------------------------
/// A credential is not an account. An account created with Google has no
/// password and never will until one is explicitly linked, so a user who came
/// back through "Continue with Email" was asked for a password that did not
/// exist and could not be created: sign-in said "wrong password", create-account
/// said "you already have an account", and the two answers pointed at each
/// other. Firebase's own resolution for this is `linkWithCredential` — attach
/// the second credential to the SAME uid — and it requires the user to be
/// signed in first. So this step comes after the Google door, not instead of it.
/// WHY `verifyEmail` EXISTS — THE INVISIBLE FIRST EMAIL
/// ---------------------------------------------------
/// Creating an account already sent a confirmation email (`AuthService.signUp`
/// fires one), and nothing told the user. They landed in the marketplace, and
/// the only mention of confirming anything was a banner on the Profile tab —
/// several taps away, and phrased as though nothing had been sent yet. So the
/// first thing a conscientious new user did on finding it was ask for an email
/// they had already been sent, then ask again, and the provider's rate limit
/// answered with "Too many attempts" for a mailbox that already held two.
///
/// This step is where that sentence now goes: said once, at the moment it is
/// true, on the screen the user is already looking at. It is NOT a wall —
/// "Continue to Help24" is always live, because verification is a nudge in
/// this product and blocking browsing on it would cost far more than it
/// protects (see EmailVerificationBanner for that reasoning).
enum _AuthStep {
  welcome,
  phoneInput,
  otpVerify,
  emailIdentify,
  emailPassword,
  emailCreate,
  verifyEmail,
  addPassword,
  profileSetup,
}

/// Production auth: Welcome → Phone/Email → OTP or password → profile setup.
class AuthScreen extends StatefulWidget {
  final String? action;
  final bool isModal;
  final VoidCallback? onSuccess;

  const AuthScreen({
    super.key,
    this.action,
    this.isModal = false,
    this.onSuccess,
  });

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  _AuthStep _step = _AuthStep.welcome;

  /// The email carried between steps, so switching between "sign in" and
  /// "create account" NEVER makes the user retype it. This single field is
  /// most of what stops the flow dead-ending.
  String _email = '';

  /// The password the user typed on the password step before we discovered
  /// their account has no password. Held only for the length of this flow, so
  /// that once Google has proved who they are we can offer to make that
  /// password real instead of asking them to invent a second one.
  String _pendingPassword = '';

  /// Ensures the auth route/modal is dismissed EXACTLY once. authStateChanges
  /// can fire several times around a successful login (credential + token
  /// refresh + profile load); without this guard a second _onSuccess() could
  /// pop the wrong route or throw.
  bool _dismissed = false;

  /// True while [_afterCredential] confirms the account's name against the
  /// profile store. Short, but it must be VISIBLE — an auth screen that sits
  /// there doing nothing after a correct password is the exact experience this
  /// change set exists to remove.
  bool _resolvingProfile = false;

  /// An account was chosen (Google button or "Sign back in") and its sign-in
  /// is running: the same overlay as [_resolvingProfile], so the two read as
  /// one loader.
  bool _signingIn = false;

  void _setSigningIn(bool value) {
    if (!mounted || _signingIn == value) return;
    setState(() => _signingIn = value);
  }

  void _goTo(_AuthStep step) {
    if (!mounted) return;
    context.read<AuthProvider>().clearError();
    setState(() {
      _step = step;
      // A next step (naming a new account, adding a password) is a screen of
      // its own, not something to wait behind.
      _signingIn = false;
    });
  }

  void _onSuccess() {
    if (_dismissed || !mounted) return;
    _dismissed = true;
    unawaited(_primeThenDismiss());
  }

  /// Signed in: before this screen goes, ask for everything Profile shows
  /// (ProfileWarmup) under the spinner that is already up, so the app the
  /// person lands in is complete on its first frame instead of growing
  /// provider rows and "Get ready to work" in front of them. Bounded by
  /// ProfileWarmup.budget; skipped when this phone already knows.
  ///
  /// The same goes for which posts this account already applied to: without
  /// it, the feed's cards grow "Applied" chips a moment after it appears.
  Future<void> _primeThenDismiss() async {
    final uid = context.read<AuthProvider>().currentUserId ?? '';
    final app = context.read<AppProvider>();
    final needsProfile = uid.isNotEmpty && !ProfileSnapshotCache.isComplete(uid);
    final needsApplied = uid.isNotEmpty && !app.appliedStateKnown(uid);
    if (needsProfile || needsApplied) {
      setState(() => _resolvingProfile = true);
      await Future.wait<void>([
        if (needsProfile) ProfileWarmup.prime(uid),
        if (needsApplied)
          app
              .loadMyApplications(uid)
              .timeout(ProfileWarmup.budget, onTimeout: () {})
              .catchError((Object _) {}),
      ]);
      if (!mounted) return;
    }
    if (widget.onSuccess != null) {
      widget.onSuccess!.call();
    } else if (Navigator.canPop(context)) {
      Navigator.of(context).pop(true);
    }
  }

  /// Where "back" goes from each step. Modelled explicitly rather than
  /// popping a stack, because several steps can be reached from more than one
  /// predecessor (create-account is reachable from identify AND from password).
  _AuthStep? get _previousStep {
    switch (_step) {
      case _AuthStep.welcome:
        return null;
      case _AuthStep.phoneInput:
      case _AuthStep.emailIdentify:
        return _AuthStep.welcome;
      case _AuthStep.otpVerify:
        return _AuthStep.phoneInput;
      case _AuthStep.emailPassword:
      case _AuthStep.emailCreate:
        return _AuthStep.emailIdentify;
      case _AuthStep.verifyEmail:
        // The account exists by now. Going back to the create form would
        // invite a second attempt at an address that is already registered.
        return null;
      case _AuthStep.addPassword:
        // The user is already signed in by the time this shows. Going back
        // would suggest the sign-in can be undone, which it cannot — "Not now"
        // is the way out, and it goes forward into the app.
        return null;
      case _AuthStep.profileSetup:
        // Deliberately no way back: the account already exists at this point,
        // and reversing would strand a nameless account.
        return null;
    }
  }

  void _back() {
    final previous = _previousStep;
    if (previous == null) return;
    if (_step == _AuthStep.otpVerify || _step == _AuthStep.phoneInput) {
      context.read<AuthProvider>().clearPhoneState();
    }
    _goTo(previous);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor:
          isDark ? AppTheme.darkBackground : AppTheme.lightBackground,
      body: SafeArea(
        child: Stack(
          children: [
            Column(
              children: [
                _buildTopBar(isDark),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    physics: const ClampingScrollPhysics(),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 220),
                      transitionBuilder: (child, animation) => FadeTransition(
                        opacity: animation,
                        child: SlideTransition(
                          position: Tween<Offset>(
                            begin: const Offset(0.04, 0),
                            end: Offset.zero,
                          ).animate(CurvedAnimation(
                            parent: animation,
                            curve: Curves.easeOutCubic,
                          )),
                          child: child,
                        ),
                      ),
                      child: KeyedSubtree(
                        key: ValueKey(_step),
                        child: _buildStep(isDark),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            // Signed in, finishing up. Blocks input so a second tap cannot
            // start another credential flow underneath.
            // ONE loader for the whole of signing in (owner, 2026-12-14: three
            // different spinners in a row looked unprofessional): from the
            // moment an account is chosen, through the sign-in and Profile's
            // warm-up, until this screen closes. The buttons show none.
            if (_resolvingProfile || _signingIn)
              Positioned.fill(
                child: ColoredBox(
                  color: (isDark
                          ? AppTheme.darkBackground
                          : AppTheme.lightBackground)
                      .withValues(alpha: 0.72),
                  child: const Center(child: CircularProgressIndicator()),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(bool isDark) {
    final canGoBack = _previousStep != null;
    final showClose = widget.isModal;
    if (!canGoBack && !showClose) return const SizedBox(height: 8);

    final iconColor =
        isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      child: Row(
        children: [
          if (canGoBack)
            IconButton(
              onPressed: _back,
              tooltip: 'Back',
              icon: Icon(AppIcons.back, size: 20, color: iconColor),
            ),
          const Spacer(),
          if (showClose)
            IconButton(
              onPressed: () => Navigator.of(context).pop(false),
              tooltip: 'Close',
              icon: Icon(AppIcons.close, color: iconColor),
            ),
        ],
      ),
    );
  }

  Widget _buildStep(bool isDark) {
    switch (_step) {
      case _AuthStep.welcome:
        return _WelcomeStep(
          action: widget.action,
          onPhone: () => _goTo(_AuthStep.phoneInput),
          onEmail: () => _goTo(_AuthStep.emailIdentify),
          onGoogleSuccess: _afterCredential,
          onBusy: _setSigningIn,
        );

      case _AuthStep.phoneInput:
        return _PhoneInputStep(onSent: () => _goTo(_AuthStep.otpVerify));

      case _AuthStep.otpVerify:
        return _OtpVerifyStep(
          onSuccess: _afterCredential,
          onRestart: () => _goTo(_AuthStep.phoneInput),
        );

      case _AuthStep.emailIdentify:
        return _EmailIdentifyStep(
          initialEmail: _email,
          onContinue: (email, status) {
            setState(() => _email = email);
            _goTo(status == AccountStatus.none
                ? _AuthStep.emailCreate
                : _AuthStep.emailPassword);
          },
        );

      case _AuthStep.emailPassword:
        return _EmailPasswordStep(
          email: _email,
          onSuccess: _afterCredential,
          onCreateAccount: () => _goTo(_AuthStep.emailCreate),
          onChangeEmail: () => _goTo(_AuthStep.emailIdentify),
          onGoogleSuccess: _afterGoogleFromEmailStep,
        );

      case _AuthStep.addPassword:
        return _AddPasswordStep(
          email: _email,
          password: _pendingPassword,
          onDone: _afterCredential,
        );

      case _AuthStep.emailCreate:
        return _EmailCreateStep(
          email: _email,
          // A brand-new email account is the ONE path that lands on the
          // confirmation step: the address is unproven and an email is already
          // in flight. Every other route in (phone, Google, returning
          // password) either has no address to confirm or has one the provider
          // has already verified, and stopping those users to tell them about
          // an email nobody sent would be noise.
          onSuccess: () => _goTo(_AuthStep.verifyEmail),
          onSignInInstead: () => _goTo(_AuthStep.emailPassword),
          onChangeEmail: () => _goTo(_AuthStep.emailIdentify),
        );

      case _AuthStep.verifyEmail:
        return _VerifyEmailStep(email: _email, onContinue: _afterCredential);

      case _AuthStep.profileSetup:
        return _ProfileSetupStep(onDone: _onSuccess);
    }
  }

  /// Google succeeded from inside the EMAIL flow — the user came looking for a
  /// password door and we sent them through the one their account actually has.
  ///
  /// They are now signed in, on the correct uid, and nothing further is
  /// required. The offer to attach the password they already typed is made only
  /// when all three of these hold:
  ///
  ///   * the account has no password yet — otherwise there is nothing to add;
  ///   * the typed password is one we would have accepted at sign-up — a
  ///     half-typed guess must never become someone's real credential;
  ///   * the signed-in account's address MATCHES the address they typed. This
  ///     is the one that matters. The Google chooser lets a user pick any of
  ///     their accounts, and if they picked a different one, attaching a
  ///     password for the email they typed would be writing one account's
  ///     credential onto another. Firebase would refuse it — but the app must
  ///     not ask.
  Future<void> _afterGoogleFromEmailStep(String typedPassword) async {
    if (!mounted) return;
    _pendingPassword = typedPassword;
    final auth = context.read<AuthProvider>();
    final signedInEmail = (auth.currentUserEmail ?? '').trim().toLowerCase();
    final typedEmail = _email.trim().toLowerCase();

    final canOfferPassword = !auth.hasPassword &&
        AuthService.validatePassword(_pendingPassword) == null &&
        signedInEmail.isNotEmpty &&
        signedInEmail == typedEmail;

    if (canOfferPassword) {
      _goTo(_AuthStep.addPassword);
      return;
    }
    _pendingPassword = '';
    await _afterCredential();
  }

  /// Single landing point after ANY successful credential (phone, email,
  /// Google): decide whether the account still needs a name before letting it
  /// loose in the marketplace, where the name is attached to every job and
  /// review.
  Future<void> _afterCredential() async {
    if (!mounted) return;
    // Whatever route got us here, the password is spent. It is held only for
    // the length of the linking offer and never beyond it.
    _pendingPassword = '';
    final auth = context.read<AuthProvider>();
    if (!auth.needsProfileSetup) {
      _onSuccess();
      return;
    }

    // The credential says there is no name — but for phone accounts the name
    // lives in the Help24 profile, not in the credential, so a RETURNING user
    // would be asked to name themselves again and the screen would never
    // dismiss. Confirm against the profile store before stopping them.
    setState(() => _resolvingProfile = true);
    final hasProfile = await auth.resolveProfile();
    if (!mounted) return;
    setState(() => _resolvingProfile = false);

    if (hasProfile) {
      _onSuccess();
    } else {
      _goTo(_AuthStep.profileSetup);
    }
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Welcome
// ═══════════════════════════════════════════════════════════════════════════

class _WelcomeStep extends StatefulWidget {
  final String? action;
  final VoidCallback onPhone;
  final VoidCallback onEmail;
  final VoidCallback onGoogleSuccess;

  /// Shows (true) or clears (false) the screen's one loader.
  final ValueChanged<bool> onBusy;

  const _WelcomeStep({
    this.action,
    required this.onPhone,
    required this.onEmail,
    required this.onGoogleSuccess,
    required this.onBusy,
  });

  @override
  State<_WelcomeStep> createState() => _WelcomeStepState();
}

class _WelcomeStepState extends State<_WelcomeStep> {
  bool _googleLoading = false;

  @override
  void initState() {
    super.initState();
    // The person has just opened sign-in: if this phone has a Google account
    // that signed in to Help24 before, offer it ("Sign back in to Help24 with
    // Google"). Whether to ask at all is SignBackIn's call (rules there).
    WidgetsBinding.instance.addPostFrameCallback((_) => _offerSignBackIn());
  }

  Future<void> _offerSignBackIn() async {
    if (!mounted || _googleLoading) return;
    final auth = context.read<AuthProvider>();
    final choice = await SignBackIn.offer(
      signedIn: auth.isLoggedIn,
      // Nullable read: a screen hosted without the connectivity provider (a
      // test, a future entry point) treats the network as unknown, not down.
      offline: context.read<ConnectivityProvider?>()?.isOffline ?? false,
    );
    // Something else started meanwhile (the Google button, another step).
    if (choice == null || !mounted || _googleLoading || auth.isLoggedIn) return;
    _googleLoading = true;
    widget.onBusy(true); // the one loader, straight after Google's sheet
    final ok = await auth.signInWithGoogleIdToken(choice.idToken);
    _googleLoading = false;
    if (!mounted) return;
    if (ok) {
      widget.onGoogleSuccess(); // keeps the loader until the screen closes
    } else {
      widget.onBusy(false);
    }
  }

  Future<void> _signInWithGoogle() async {
    if (_googleLoading) return;
    _googleLoading = true;
    final ok = await context.read<AuthProvider>().signInWithGoogle(
          onChosen: () => widget.onBusy(true),
        );
    _googleLoading = false;
    if (!mounted) return;
    if (ok) {
      widget.onGoogleSuccess();
    } else {
      widget.onBusy(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textColor =
        isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;
    final subColor =
        isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;
    final auth = context.watch<AuthProvider>();

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 12),
          // THE MARK, NOT THE LOCKUP. The lockup carries the wordmark, and the
          // 'Help24' headline is the very next widget — using it here would set
          // the name twice. Mark plus headline already IS a vertical lockup.
          //
          // Vector, so the gaps either side of the gold bar stay open at any
          // size; and the variant follows the theme, because the uprights are
          // Ink on light and Bone on dark. Hardcoding either one makes the mark
          // vanish into the background in the other mode. Height is left to
          // follow the 60:56 viewBox rather than forced square.
          Center(
            child: SvgPicture.asset(
              isDark
                  ? 'assets/brand/help24-mark-on-dark.svg'
                  : 'assets/brand/help24-mark.svg',
              width: 80,
            ),
          ),
          const SizedBox(height: 20),
          Text(
            'Help24',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                  color: textColor,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                ),
          ),
          const SizedBox(height: 6),
          Text(
            'Find help. Offer services.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(color: subColor),
          ),
          if (widget.action != null) ...[
            const SizedBox(height: 14),
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: AppTheme.primaryAccent.withValues(alpha: 0.10),
                  borderRadius: AppRadius.mdAll,
                ),
                child: Text(
                  'Continue to ${widget.action}',
                  style: const TextStyle(
                    color: AppTheme.primaryAccent,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 36),

          if (auth.failure != null) ...[
            _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
            const SizedBox(height: 16),
          ],

          // One verb — "Continue" — on every route in. The user is not asked
          // to declare whether they are new here; that is the app's job.
          _AuthButton(
            label: 'Continue with email',
            icon: AppIcons.email,
            onPressed: widget.onEmail,
            primary: true,
          ),
          const SizedBox(height: 12),
          // Switched off until Firebase can send codes (config/auth_methods.dart):
          // shown, dimmed, saying so, rather than a door that fails after the
          // number is typed.
          _AuthButton(
            label: kPhoneSignInEnabled ? 'Continue with phone' : kPhoneSignInUnavailable,
            icon: AppIcons.call,
            onPressed: kPhoneSignInEnabled ? widget.onPhone : null,
            primary: false,
          ),
          const SizedBox(height: 20),
          const _OrLabel(),
          const SizedBox(height: 16),
          // No spinner of its own: the screen's one loader takes over once an
          // account is chosen.
          _GoogleSignInButton(
            loading: false,
            onPressed: _signInWithGoogle,
          ),
          const SizedBox(height: 24),
          const _LegalFootnote(),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Phone
// ═══════════════════════════════════════════════════════════════════════════

class _PhoneInputStep extends StatefulWidget {
  final VoidCallback onSent;

  const _PhoneInputStep({required this.onSent});

  @override
  State<_PhoneInputStep> createState() => _PhoneInputStepState();
}

class _PhoneInputStepState extends State<_PhoneInputStep> {
  final _controller = TextEditingController();
  final _fieldKey = GlobalKey<State<PhoneNumberField>>();
  String _national = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _isComplete => KenyanPhone.isValidNational(_national);

  Future<void> _send() async {
    final auth = context.read<AuthProvider>();
    final error = KenyanPhone.submitError(_national);
    if (error != null) {
      // Tell the FIELD, not a banner: the mistake is in the field, so that is
      // where the correction belongs.
      (_fieldKey.currentState as dynamic)?.markSubmitted();
      auth.clearError();
      return;
    }
    final e164 = KenyanPhone.toE164(_national);
    if (e164 == null) return;

    FocusScope.of(context).unfocus();
    final ok = await auth.sendOtp(e164);
    if (ok && mounted) widget.onSent();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: "What's your number?",
            subtitle: "We'll text you a 6-digit code to confirm it's you.",
            isDark: isDark,
          ),
          const SizedBox(height: 28),
          if (auth.failure != null) ...[
            _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
            const SizedBox(height: 16),
          ],
          PhoneNumberField(
            key: _fieldKey,
            controller: _controller,
            onChanged: (national) => setState(() => _national = national),
            onSubmitted: (_) => _send(),
          ),
          const SizedBox(height: 28),
          _PrimaryButton(
            label: 'Send code',
            loading: auth.isLoading,
            // Disabled until the number is actually dialable: a button that
            // can only fail should not be pressable.
            onPressed: _isComplete ? _send : null,
          ),
          const SizedBox(height: 16),
          _SmsCostNote(isDark: isDark),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// OTP
// ═══════════════════════════════════════════════════════════════════════════

class _OtpVerifyStep extends StatefulWidget {
  final VoidCallback onSuccess;
  final VoidCallback onRestart;

  const _OtpVerifyStep({required this.onSuccess, required this.onRestart});

  @override
  State<_OtpVerifyStep> createState() => _OtpVerifyStepState();
}

class _OtpVerifyStepState extends State<_OtpVerifyStep> {
  final _otpKey = GlobalKey<OtpInputState>();

  /// Resend backs off: 30s, then 60s, then 120s. A fixed 30s window lets a
  /// user with no signal burn through the SMS quota in a couple of minutes and
  /// hit a provider-level block that lasts far longer.
  static const List<int> _backoffSeconds = [30, 60, 120];
  int _resendCount = 0;
  int _remaining = 0;
  Timer? _timer;
  bool _hasError = false;

  @override
  void initState() {
    super.initState();
    _startCountdown();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final auth = context.read<AuthProvider>();
      // Android instant verification may have already signed the user in
      // before this screen even painted.
      if (auth.isLoggedIn) {
        auth.clearPhoneState();
        widget.onSuccess();
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startCountdown() {
    final seconds =
        _backoffSeconds[_resendCount.clamp(0, _backoffSeconds.length - 1)];
    _timer?.cancel();
    setState(() => _remaining = seconds);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remaining <= 1) {
        _timer?.cancel();
        setState(() => _remaining = 0);
        return;
      }
      setState(() => _remaining--);
    });
  }

  Future<void> _verify(String code) async {
    final auth = context.read<AuthProvider>();
    setState(() => _hasError = false);
    final ok = await auth.verifyOtp(code);
    if (!mounted) return;
    if (ok) {
      widget.onSuccess();
      return;
    }
    // Wrong code: shake, clear, and hand focus straight back so the next
    // attempt costs one tap less than it used to.
    setState(() => _hasError = true);
    _otpKey.currentState?.clear();
    if (auth.failure?.recovery == AuthRecovery.restartPhone) {
      widget.onRestart();
    }
  }

  Future<void> _resend() async {
    if (_remaining > 0) return;
    final auth = context.read<AuthProvider>();
    setState(() => _hasError = false);
    _otpKey.currentState?.clear();
    final ok = await auth.resendOtp();
    if (!mounted) return;
    if (ok) {
      setState(() => _resendCount++);
      _startCountdown();
    } else if (auth.failure?.recovery == AuthRecovery.restartPhone) {
      widget.onRestart();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();
    final phone = auth.pendingPhoneNumber ?? '';
    final display =
        phone.isEmpty ? 'your phone' : KenyanPhone.formatE164ForDisplay(phone);

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: 'Enter your code',
            subtitle: 'We sent a 6-digit code to $display.',
            isDark: isDark,
          ),
          const SizedBox(height: 28),
          if (auth.failure != null) ...[
            _FailureCard(
              failure: auth.failure!,
              onDismiss: auth.clearError,
              onAction: auth.failure!.recovery == AuthRecovery.resendCode
                  ? () {
                      auth.clearError();
                      setState(() => _remaining = 0);
                      _resend();
                    }
                  : auth.failure!.recovery == AuthRecovery.restartPhone
                      ? widget.onRestart
                      : null,
            ),
            const SizedBox(height: 20),
          ],
          OtpInput(
            key: _otpKey,
            enabled: !auth.isLoading,
            hasError: _hasError,
            // Auto-submits the moment the sixth digit lands — no button to
            // hunt for, which is also what makes SMS autofill feel instant.
            onCompleted: _verify,
            onChanged: (_) {
              if (_hasError) setState(() => _hasError = false);
            },
          ),
          const SizedBox(height: 24),
          if (auth.isLoading)
            const Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
            )
          else
            _ResendRow(
              remaining: _remaining,
              onResend: _resend,
              isDark: isDark,
            ),
          const SizedBox(height: 20),
          Center(
            child: TextButton(
              onPressed: widget.onRestart,
              child: const Text('Use a different number'),
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class _ResendRow extends StatelessWidget {
  final int remaining;
  final VoidCallback onResend;
  final bool isDark;

  const _ResendRow({
    required this.remaining,
    required this.onResend,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final subColor =
        isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;
    if (remaining > 0) {
      final label = remaining >= 60
          ? '${(remaining / 60).ceil()} min'
          : '${remaining}s';
      return Center(
        child: Text(
          'Didn’t get it? You can ask for a new code in $label',
          textAlign: TextAlign.center,
          style: TextStyle(color: subColor, fontSize: 14),
        ),
      );
    }
    return Center(
      child: TextButton.icon(
        onPressed: onResend,
        icon: const Icon(AppIcons.refresh, size: 18),
        label: const Text('Send a new code'),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Email — step 1: identify
// ═══════════════════════════════════════════════════════════════════════════

/// Asks for the email and nothing else, then decides which door to open.
class _EmailIdentifyStep extends StatefulWidget {
  final String initialEmail;
  final void Function(String email, AccountStatus status) onContinue;

  const _EmailIdentifyStep({
    required this.initialEmail,
    required this.onContinue,
  });

  @override
  State<_EmailIdentifyStep> createState() => _EmailIdentifyStepState();
}

class _EmailIdentifyStepState extends State<_EmailIdentifyStep> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialEmail);
  bool _checking = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _continue() async {
    final email = _controller.text.trim();
    final auth = context.read<AuthProvider>();

    if (!AuthService.isValidEmail(email)) {
      auth.setFailure(const AuthFailure(
        title: 'Check your email',
        message: "That email address doesn't look right.",
      ));
      return;
    }

    FocusScope.of(context).unfocus();
    auth.clearError();
    setState(() => _checking = true);
    final status = await auth.lookupAccount(email);
    if (!mounted) return;
    setState(() => _checking = false);

    // `unknown` (enumeration protection on) routes to the password step: it is
    // the correct guess for a returning user, and if it turns out to be wrong
    // the password step offers "Create account" with the email carried over.
    widget.onContinue(email, status);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: "What's your email?",
            // The previous line described the app's own routing logic —
            // "we'll check whether you already have an account and take you to
            // the right place". That is a note to the engineer who built the
            // step, not information the user can act on: they typed an email
            // either way. Say what the step is FOR instead.
            subtitle: 'Sign in, or create your account.',
            isDark: isDark,
          ),
          const SizedBox(height: 28),
          if (auth.failure != null) ...[
            _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
            const SizedBox(height: 16),
          ],
          _AuthField(
            controller: _controller,
            hint: 'you@example.com',
            icon: AppIcons.email,
            keyboardType: TextInputType.emailAddress,
            action: TextInputAction.done,
            autofocus: true,
            autofillHints: const [AutofillHints.email],
            onSubmitted: (_) => _continue(),
          ),
          const SizedBox(height: 24),
          _PrimaryButton(
            label: 'Continue',
            loading: _checking,
            onPressed: _continue,
          ),
          const SizedBox(height: 24),
          const _LegalFootnote(),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Email — step 2a: password (returning user)
// ═══════════════════════════════════════════════════════════════════════════

class _EmailPasswordStep extends StatefulWidget {
  final String email;
  final VoidCallback onSuccess;
  final VoidCallback onCreateAccount;
  final VoidCallback onChangeEmail;

  /// Google signed the user in from THIS step. The parent decides what happens
  /// next — including whether to offer to keep the password they just typed.
  final void Function(String typedPassword) onGoogleSuccess;

  const _EmailPasswordStep({
    required this.email,
    required this.onSuccess,
    required this.onCreateAccount,
    required this.onChangeEmail,
    required this.onGoogleSuccess,
  });

  @override
  State<_EmailPasswordStep> createState() => _EmailPasswordStepState();
}

class _EmailPasswordStepState extends State<_EmailPasswordStep> {
  final _password = TextEditingController();
  bool _obscure = true;
  bool _googleLoading = false;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final auth = context.read<AuthProvider>();
    if (_password.text.isEmpty) {
      auth.setFailure(const AuthFailure(
        title: 'Enter your password',
        message: 'Type the password for this account to continue.',
      ));
      return;
    }
    FocusScope.of(context).unfocus();
    final ok = await auth.signIn(email: widget.email, password: _password.text);
    if (ok && mounted) widget.onSuccess();
  }

  /// The other door. Offered because an account created with Google genuinely
  /// has no password — so "reset your password" is advice that cannot succeed,
  /// and this is the only route that actually opens the account.
  Future<void> _useGoogle() async {
    FocusScope.of(context).unfocus();
    setState(() => _googleLoading = true);
    final ok = await context.read<AuthProvider>().signInWithGoogle();
    if (!mounted) return;
    setState(() => _googleLoading = false);
    if (ok) widget.onGoogleSuccess(_password.text);
  }

  void _showForgotPassword() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _ForgotPasswordSheet(
        initialEmail: widget.email,
        onClose: () => Navigator.pop(ctx),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();
    final failure = auth.failure;

    // The ways a sign-in attempt can tell us we guessed the wrong door.
    final offerCreate = failure?.recovery == AuthRecovery.createAccount;
    final offerGoogle = failure?.recovery == AuthRecovery.useGoogle;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: 'Welcome back',
            subtitle: 'Enter your password to continue.',
            isDark: isDark,
          ),
          const SizedBox(height: 16),
          _EmailChip(email: widget.email, onChange: widget.onChangeEmail),
          const SizedBox(height: 20),
          if (failure != null) ...[
            _FailureCard(
              failure: failure,
              onDismiss: auth.clearError,
              onAction: offerCreate
                  ? widget.onCreateAccount
                  : offerGoogle
                      ? _useGoogle
                      : failure.recovery == AuthRecovery.resetPassword
                          ? _showForgotPassword
                          : null,
            ),
            const SizedBox(height: 16),
          ],
          _AuthField(
            controller: _password,
            hint: 'Password',
            icon: AppIcons.locked,
            obscure: _obscure,
            autofocus: true,
            action: TextInputAction.done,
            autofillHints: const [AutofillHints.password],
            onSubmitted: (_) => _signIn(),
            suffixIcon: _ObscureToggle(
              obscured: _obscure,
              isDark: isDark,
              onTap: () => setState(() => _obscure = !_obscure),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _showForgotPassword,
              child: const Text('Forgot password?'),
            ),
          ),
          const SizedBox(height: 8),
          _PrimaryButton(
            label: 'Sign in',
            loading: auth.isLoading && !_googleLoading,
            onPressed: _signIn,
          ),
          const SizedBox(height: 16),
          // Always present, not only after a failure — the same rule the
          // "create a new one" switch below follows. A user who remembers they
          // joined with Google should not have to fail a password prompt first
          // to be shown the door that actually opens their account.
          _GoogleSignInButton(
            loading: _googleLoading,
            onPressed: _useGoogle,
          ),
          const SizedBox(height: 20),
          // Always present, not only after a failure: a user who knows they
          // are new should never have to fail first to find the way forward.
          _InlineSwitch(
            question: 'Not your account?',
            actionLabel: 'Create a new one',
            onTap: widget.onCreateAccount,
            isDark: isDark,
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Email — step 2c: add a password to the account Google just opened
// ═══════════════════════════════════════════════════════════════════════════

/// The step that ends the dead end.
///
/// The user is ALREADY SIGNED IN by the time this appears — Google proved who
/// they are, on the uid that owns their jobs, chats, reviews and payout
/// history. Nothing here is required, and "Not now" is a complete answer that
/// goes straight into the app.
///
/// What it offers is the thing that was missing: attaching the password they
/// already typed to the account they already have, via `linkWithCredential`.
/// Because linking is defined onto the CURRENT user, this cannot mint a second
/// account — the uid before and after is the same uid. That is the whole
/// invariant, enforced by the shape of the call rather than by a check.
class _AddPasswordStep extends StatefulWidget {
  final String email;
  final String password;
  final VoidCallback onDone;

  const _AddPasswordStep({
    required this.email,
    required this.password,
    required this.onDone,
  });

  @override
  State<_AddPasswordStep> createState() => _AddPasswordStepState();
}

class _AddPasswordStepState extends State<_AddPasswordStep> {
  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: "You're in",
            subtitle:
                'You joined with Google, so there was no password to check. '
                'Want to use the one you just typed next time as well?',
            isDark: isDark,
          ),
          const SizedBox(height: 16),
          _EmailChip(email: widget.email, onChange: null),
          const SizedBox(height: 20),
          if (auth.failure != null) ...[
            _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
            const SizedBox(height: 16),
          ],
          _PrimaryButton(
            label: 'Add this password',
            loading: auth.isLoading,
            onPressed: _addPassword,
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: auth.isLoading ? null : _skip,
            child: const Text('Not now'),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Future<void> _addPassword() async {
    final auth = context.read<AuthProvider>();
    final ok = await auth.linkEmailPassword(
      email: widget.email,
      password: widget.password,
    );
    if (!mounted) return;
    // Either way the user is signed in and their session is untouched, so a
    // failure here must never trap them on this screen — the card above says
    // what happened, and "Not now" is still a way forward. Only a success
    // advances automatically.
    if (ok) widget.onDone();
  }

  void _skip() {
    context.read<AuthProvider>().clearError();
    widget.onDone();
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Email — step 2b: create account (new user)
// ═══════════════════════════════════════════════════════════════════════════

class _EmailCreateStep extends StatefulWidget {
  final String email;
  final VoidCallback onSuccess;
  final VoidCallback onSignInInstead;
  final VoidCallback onChangeEmail;

  const _EmailCreateStep({
    required this.email,
    required this.onSuccess,
    required this.onSignInInstead,
    required this.onChangeEmail,
  });

  @override
  State<_EmailCreateStep> createState() => _EmailCreateStepState();
}

class _EmailCreateStepState extends State<_EmailCreateStep> {
  final _firstName = TextEditingController();
  final _lastName = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  bool _obscure = true;
  bool _obscureConfirm = true;
  String _passwordValue = '';

  @override
  void dispose() {
    _firstName.dispose();
    _lastName.dispose();
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final auth = context.read<AuthProvider>();

    // Same name rules as the rest of the product (migration 087 makes the
    // 30-day change cooldown authoritative), applied at the point of entry so
    // a user is never allowed to set a name they would immediately be stuck
    // with and unable to correct.
    //
    // Two fields, one stored value: see NameValidator.checkParts for why the
    // split stops at the screen and never reaches the schema.
    final nameCheck = NameValidator.checkParts(_firstName.text, _lastName.text);
    if (!nameCheck.ok) {
      auth.setFailure(AuthFailure(
        title: 'Check your name',
        message: nameCheck.message!,
      ));
      return;
    }

    final passwordError = AuthService.validatePassword(_password.text);
    if (passwordError != null) {
      auth.setFailure(AuthFailure(
        title: 'Choose a stronger password',
        message: passwordError,
      ));
      return;
    }

    // Checked here, before the account is created, because a typo in a password
    // nobody can see becomes an account the owner cannot sign back into — and
    // the only remedy left is a reset email. Confirming costs one field.
    if (_confirm.text != _password.text) {
      auth.setFailure(const AuthFailure(
        title: "Those passwords don't match",
        message: 'Re-enter the same password in both fields.',
      ));
      return;
    }

    FocusScope.of(context).unfocus();
    final ok = await auth.signUp(
      email: widget.email,
      password: _password.text,
      name: nameCheck.normalized,
    );
    if (ok && mounted) widget.onSuccess();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();
    final failure = auth.failure;
    final offerSignIn = failure?.recovery == AuthRecovery.signIn;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: 'Create your account',
            // The previous line was "Two details and you're in" — a promise
            // the form directly below it broke, since it asks for four. Copy
            // that the next glance disproves costs more trust than it buys.
            subtitle: 'Use the name people will see on your posts and messages.',
            isDark: isDark,
          ),
          const SizedBox(height: 16),
          _EmailChip(email: widget.email, onChange: widget.onChangeEmail),
          const SizedBox(height: 20),
          if (failure != null) ...[
            _FailureCard(
              failure: failure,
              onDismiss: auth.clearError,
              // "Already registered" becomes a BUTTON that carries the email
              // to the password step — never a sentence telling the user to go
              // back and start again.
              onAction: offerSignIn ? widget.onSignInInstead : null,
            ),
            const SizedBox(height: 16),
          ],
          // Two fields, not one. A single "First and last name" box is the
          // shape that produces "john", because nothing in it says a second
          // word is expected until the form rejects the first attempt. Two
          // labelled boxes ask the question directly, and they let the phone's
          // autofill put the right half in each — Android offers given and
          // family name separately and had nowhere to put them before.
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _AuthField(
                  controller: _firstName,
                  hint: 'First name',
                  autofocus: true,
                  textCapitalization: TextCapitalization.words,
                  action: TextInputAction.next,
                  autofillHints: const [AutofillHints.givenName],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _AuthField(
                  controller: _lastName,
                  hint: 'Last name',
                  textCapitalization: TextCapitalization.words,
                  action: TextInputAction.next,
                  autofillHints: const [AutofillHints.familyName],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _AuthField(
            controller: _password,
            hint: 'Create a password',
            icon: AppIcons.locked,
            obscure: _obscure,
            action: TextInputAction.next,
            autofillHints: const [AutofillHints.newPassword],
            onChanged: (v) => setState(() => _passwordValue = v),
            suffixIcon: _ObscureToggle(
              obscured: _obscure,
              isDark: isDark,
              onTap: () => setState(() => _obscure = !_obscure),
            ),
          ),
          const SizedBox(height: 10),
          _PasswordStrengthBar(password: _passwordValue, isDark: isDark),
          const SizedBox(height: 10),
          _AuthField(
            controller: _confirm,
            hint: 'Confirm password',
            icon: AppIcons.locked,
            obscure: _obscureConfirm,
            action: TextInputAction.done,
            autofillHints: const [AutofillHints.newPassword],
            onSubmitted: (_) => _create(),
            suffixIcon: _ObscureToggle(
              obscured: _obscureConfirm,
              isDark: isDark,
              onTap: () => setState(() => _obscureConfirm = !_obscureConfirm),
            ),
          ),
          const SizedBox(height: 20),
          _PrimaryButton(
            label: 'Create account',
            loading: auth.isLoading,
            onPressed: _create,
          ),
          const SizedBox(height: 20),
          _InlineSwitch(
            question: 'Already have an account?',
            actionLabel: 'Sign in',
            onTap: widget.onSignInInstead,
            isDark: isDark,
          ),
          const SizedBox(height: 16),
          const _LegalFootnote(),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Email — step 3: confirm the address
// ═══════════════════════════════════════════════════════════════════════════

/// Said once, at the moment it is true: an email is on its way.
///
/// TWO PAUSES, TWO MEANINGS, AND THE UI MUST NOT CONFLATE THEM
/// ----------------------------------------------------------
/// The countdown on "Send it again" is HELP24's pacing. It is exact, it is
/// ours, and counting it down to the second is honest.
///
/// When the provider answers with its own rate limit, the copy changes to say
/// so and the button waits out a conservative floor — but it never claims to
/// know when the provider will relent, because that window is adaptive and
/// unpublished. A clock that reaches zero and fails again would be a worse lie
/// than no clock at all. See [EmailVerificationCooldown].
class _VerifyEmailStep extends StatefulWidget {
  final String email;
  final VoidCallback onContinue;

  const _VerifyEmailStep({required this.email, required this.onContinue});

  @override
  State<_VerifyEmailStep> createState() => _VerifyEmailStepState();
}

class _VerifyEmailStepState extends State<_VerifyEmailStep>
    with WidgetsBindingObserver {
  Timer? _ticker;
  Duration _wait = Duration.zero;
  bool _sending = false;
  bool _justSent = false;

  @override
  void initState() {
    super.initState();
    // THE USER LEAVES THIS SCREEN TO DO WHAT IT ASKS.
    //
    // They switch to their mail app, tap the link, a browser confirms it, and
    // they come back. Nothing in that sequence tells this process anything:
    // `emailVerified` is cached on the local user object and the identity
    // stream does not fire for it. Without this observer the screen would
    // still be asking for something already done — the exact state the user
    // has just proved they finished.
    WidgetsBinding.instance.addObserver(this);
    // `signUp` already dispatched one and armed the pause. Read it rather than
    // starting a fresh clock, or the screen would offer a resend the service
    // is about to refuse.
    _syncWait();
    // Covers the case where it was confirmed before this screen ever appeared.
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkVerified());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _checkVerified();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _syncWait() async {
    final left = await AuthService.verificationResendWait();
    if (!mounted) return;
    setState(() => _wait = left);
    _ticker?.cancel();
    if (left <= Duration.zero) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return timer.cancel();
      final next = _wait - const Duration(seconds: 1);
      setState(() => _wait = next.isNegative ? Duration.zero : next);
      if (_wait <= Duration.zero) timer.cancel();
    });
  }

  Future<void> _checkVerified() async {
    if (!mounted) return;
    final verified = await context.read<AuthProvider>().refreshEmailVerified();
    if (verified && mounted) widget.onContinue();
  }

  Future<void> _resend() async {
    final auth = context.read<AuthProvider>();
    setState(() {
      _sending = true;
      _justSent = false;
    });
    final ok = await auth.sendVerificationEmail();
    if (!mounted) return;
    setState(() {
      _sending = false;
      _justSent = ok;
    });
    // Either way the pause moved — a success arms the next one, a provider
    // refusal arms the longer floor. Reading it back is what keeps the button
    // and the service telling the same story.
    await _syncWait();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();
    final waiting = _wait > Duration.zero;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: 'Confirm your email',
            subtitle: _justSent
                ? 'Sent. Open the link in your inbox to confirm this address.'
                : 'We sent a link to your inbox. Open it to confirm this '
                    'address is yours.',
            isDark: isDark,
          ),
          const SizedBox(height: 16),
          _EmailChip(email: widget.email, onChange: null),
          const SizedBox(height: 20),
          if (auth.failure != null) ...[
            _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
            const SizedBox(height: 16),
          ],
          // The account is real and usable right now. Confirming protects the
          // way back IN if the password is ever forgotten — it is not a gate,
          // and the primary button says so.
          _PrimaryButton(
            label: 'Continue to Help24',
            loading: false,
            onPressed: widget.onContinue,
          ),
          const SizedBox(height: 12),
          Center(
            child: TextButton(
              onPressed: (_sending || waiting) ? null : _resend,
              child: Text(
                _sending
                    ? 'Sending…'
                    : waiting
                        ? 'Send it again in ${EmailVerificationCooldown.format(_wait)}'
                        : 'Send it again',
              ),
            ),
          ),
          const SizedBox(height: 8),
          Center(
            child: Text(
              'Not there? Check your spam folder.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: isDark
                    ? AppTheme.darkTextTertiary
                    : AppTheme.lightTextTertiary,
              ),
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

/// Length-first strength feedback. Deliberately not a scold: it explains what
/// would make the password better rather than blocking on character classes,
/// which is what pushes people towards `Password1!` and a sticky note.
class _PasswordStrengthBar extends StatelessWidget {
  final String password;
  final bool isDark;

  const _PasswordStrengthBar({required this.password, required this.isDark});

  @override
  Widget build(BuildContext context) {
    if (password.isEmpty) {
      return Text(
        'Use at least ${AuthService.minPasswordLength} characters.',
        style: TextStyle(
          fontSize: 12.5,
          color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
        ),
      );
    }

    final score = AuthService.passwordStrength(password);
    // "Too weak", not "Too short". Zero is now returned for anything the
    // validator refuses — which includes an all-digit password of any length —
    // and calling that one "too short" would be simply untrue.
    const labels = ['Too weak', 'Okay', 'Good', 'Strong'];
    const colors = [
      AppTheme.errorRed,
      AppTheme.warningOrange,
      AppTheme.secondaryAccent,
      AppTheme.successGreen,
    ];

    return Row(
      children: [
        for (var i = 0; i < 3; i++) ...[
          Expanded(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              height: 4,
              decoration: BoxDecoration(
                color: i < score
                    ? colors[score]
                    : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
                borderRadius: AppRadius.pillAll,
              ),
            ),
          ),
          if (i < 2) const SizedBox(width: 6),
        ],
        const SizedBox(width: 12),
        SizedBox(
          width: 66,
          child: Text(
            labels[score],
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: colors[score],
            ),
          ),
        ),
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Profile setup
// ═══════════════════════════════════════════════════════════════════════════

class _ProfileSetupStep extends StatefulWidget {
  final VoidCallback onDone;

  const _ProfileSetupStep({required this.onDone});

  @override
  State<_ProfileSetupStep> createState() => _ProfileSetupStepState();
}

class _ProfileSetupStepState extends State<_ProfileSetupStep> {
  final _firstName = TextEditingController();
  final _lastName = TextEditingController();
  final _agentCode = TextEditingController();
  String? _agentCodeError;
  XFile? _pickedFile;
  bool _uploading = false;

  @override
  void dispose() {
    _firstName.dispose();
    _lastName.dispose();
    _agentCode.dispose();
    super.dispose();
  }

  Future<void> _pickImage() async {
    try {
      final picker = ImagePicker();
      final xFile = await picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 512,
        imageQuality: 85,
      );
      if (xFile != null && mounted) setState(() => _pickedFile = xFile);
    } catch (e) {
      debugPrint('[AUTH] image pick cancelled or failed: ${e.runtimeType}');
    }
  }

  Future<void> _submit() async {
    final auth = context.read<AuthProvider>();
    final check = NameValidator.checkParts(_firstName.text, _lastName.text);
    if (!check.ok) {
      auth.setFailure(AuthFailure(
        title: 'Check your name',
        message: check.message!,
      ));
      return;
    }

    // Optional. Checked for shape here; kept as pending and credited by the
    // server once Home opens (AgentCodeService) — a wrong code is explained
    // there and can be fixed in Profile, never a reason to stop sign-up.
    final typed = _agentCode.text.trim();
    final agentCode = typed.isEmpty ? null : AgentCodeService.normalize(typed);
    if (typed.isNotEmpty && agentCode == null) {
      setState(() => _agentCodeError = 'Agent codes look like H24-7K3Q. You can also leave this empty.');
      return;
    }
    setState(() => _agentCodeError = null);
    if (agentCode != null) await AgentCodeService.setPending(agentCode, AgentCodeMethod.code);
    if (!mounted) return;

    FocusScope.of(context).unfocus();
    setState(() => _uploading = true);
    String? photoUrl;
    if (_pickedFile != null) {
      try {
        photoUrl = await StorageService.uploadProfileImage(
          _pickedFile!,
          auth.currentUserId ?? '',
        );
      } catch (e) {
        // A failed avatar upload must not block account setup — the photo is
        // optional and can be added later from the profile screen.
        debugPrint('[AUTH] avatar upload failed: ${e.runtimeType}');
      }
    }
    if (!mounted) return;
    setState(() => _uploading = false);
    final ok = await auth.updateProfile(
      name: check.normalized,
      photoUrl: photoUrl,
    );
    if (ok && mounted) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _StepHeading(
            title: 'What should we call you?',
            subtitle: 'Use the name people will see on your posts and messages.',
            isDark: isDark,
          ),
          const SizedBox(height: 28),
          if (auth.failure != null) ...[
            _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
            const SizedBox(height: 16),
          ],
          Center(
            child: GestureDetector(
              onTap: _pickImage,
              child: Container(
                width: 100,
                height: 100,
                decoration: BoxDecoration(
                  color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
                  borderRadius: AppRadius.pillAll,
                  border: Border.all(
                    color: _pickedFile != null
                        ? AppTheme.successGreen
                        : (isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
                    width: 2,
                  ),
                ),
                child: _pickedFile != null
                    ? const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(AppIcons.photoConfirmed,
                              size: 36, color: AppTheme.successGreen),
                          SizedBox(height: 4),
                          Text(
                            'Photo added',
                            style: TextStyle(
                                fontSize: 11, color: AppTheme.successGreen),
                          ),
                        ],
                      )
                    : Icon(
                        AppIcons.camera,
                        size: 36,
                        color: isDark
                            ? AppTheme.darkTextTertiary
                            : AppTheme.lightTextTertiary,
                      ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Center(
            child: Text(
              'Add a photo (optional)',
              style: TextStyle(
                fontSize: 13,
                color: isDark
                    ? AppTheme.darkTextTertiary
                    : AppTheme.lightTextTertiary,
              ),
            ),
          ),
          const SizedBox(height: 24),
          // Split for the same reasons as the create-account step; see there.
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _AuthField(
                  controller: _firstName,
                  hint: 'First name',
                  autofocus: true,
                  textCapitalization: TextCapitalization.words,
                  action: TextInputAction.next,
                  autofillHints: const [AutofillHints.givenName],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _AuthField(
                  controller: _lastName,
                  hint: 'Last name',
                  textCapitalization: TextCapitalization.words,
                  action: TextInputAction.done,
                  autofillHints: const [AutofillHints.familyName],
                  onSubmitted: (_) => _submit(),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'You can change this once every 30 days.',
            style: TextStyle(
              fontSize: 12.5,
              color:
                  isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
            ),
          ),
          const SizedBox(height: 20),
          _AuthField(
            controller: _agentCode,
            hint: 'Agent code (optional)',
            textCapitalization: TextCapitalization.characters,
            action: TextInputAction.done,
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 6),
          Text(
            _agentCodeError ?? 'If a Help24 agent helped you sign up, enter their code.',
            style: TextStyle(
              fontSize: 12.5,
              color: _agentCodeError != null
                  ? AppTheme.errorRed
                  : (isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary),
            ),
          ),
          const SizedBox(height: 28),
          _PrimaryButton(
            label: 'Continue',
            loading: auth.isLoading || _uploading,
            onPressed: _submit,
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Forgot password
// ═══════════════════════════════════════════════════════════════════════════

class _ForgotPasswordSheet extends StatefulWidget {
  final String initialEmail;
  final VoidCallback onClose;

  const _ForgotPasswordSheet({
    required this.initialEmail,
    required this.onClose,
  });

  @override
  State<_ForgotPasswordSheet> createState() => _ForgotPasswordSheetState();
}

class _ForgotPasswordSheetState extends State<_ForgotPasswordSheet> {
  late final TextEditingController _emailController =
      TextEditingController(text: widget.initialEmail);
  bool _sent = false;

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final auth = context.read<AuthProvider>();
    final email = _emailController.text.trim();
    if (!AuthService.isValidEmail(email)) {
      auth.setFailure(const AuthFailure(
        title: 'Check your email',
        message: "That email address doesn't look right.",
      ));
      return;
    }
    FocusScope.of(context).unfocus();
    final ok = await auth.sendPasswordResetEmail(email);
    if (ok && mounted) setState(() => _sent = true);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final auth = context.watch<AuthProvider>();
    final textPrimary =
        isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;
    final textSecondary =
        isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;

    return Container(
      padding: EdgeInsets.fromLTRB(
          24, 16, 24, MediaQuery.of(context).viewInsets.bottom + 24),
      decoration: BoxDecoration(
        color: isDark ? AppTheme.darkSurface : AppTheme.lightSurface,
        borderRadius: AppRadius.sheetTop,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetHandle(margin: EdgeInsets.zero),
          const SizedBox(height: 24),
          if (_sent) ...[
            // A state marker, not a trophy. The 52px green envelope this
            // replaces was the loudest thing in the sheet, and what it
            // celebrated was a request being accepted.
            //
            // Align, not a bare Container: this Column stretches its children
            // on the cross axis, which turned a 40x40 square into a green bar
            // the full width of the sheet with the glyph marooned in the
            // middle of it. Left, because everything under it is left-aligned.
            Align(
              alignment: Alignment.centerLeft,
              child: const IconBadge(AppIcons.emailVerified,
                  color: AppTheme.successGreen),
            ),
            const SizedBox(height: 16),
            Text(
              'Check your email',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: textPrimary,
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: 8),
            // THE CONSTRAINT AND THE TONE ARE BOTH REAL, AND THEY CONFLICT.
            //
            // The sentence must stay true whether or not the address is
            // registered: a reset form that confirms which emails exist is an
            // account-harvesting tool, and that list is what phishing
            // campaigns are built from. So the conditional cannot go.
            //
            // What CAN go is everything that made the conditional sound like a
            // disclaimer. This previously ran to three paragraphs — the
            // condition, the expiry, and a separate sentence about spam and
            // promotions folders — which reads as a system explaining its own
            // rules. Two sentences carry the same five facts: the request
            // landed, where to look, how long it lasts, that it may take a
            // moment, and what to do if it does not come.
            Text(
              'If ${_emailController.text.trim()} is registered with Help24, a '
              'reset link is on its way. It works for one hour.',
              style: TextStyle(color: textSecondary, height: 1.45),
            ),
            const SizedBox(height: 10),
            Text(
              'Give it a minute. If nothing arrives, check your spam folder.',
              style: TextStyle(color: textSecondary, fontSize: 13, height: 1.45),
            ),
            const SizedBox(height: 24),
            _PrimaryButton(
                label: 'Done', loading: false, onPressed: widget.onClose),
          ] else ...[
            Text(
              'Reset your password',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: textPrimary,
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: 8),
            Text(
              "We'll email you a link to set a new one.",
              style: TextStyle(color: textSecondary, height: 1.45),
            ),
            const SizedBox(height: 20),
            if (auth.failure != null) ...[
              _FailureCard(failure: auth.failure!, onDismiss: auth.clearError),
              const SizedBox(height: 16),
            ],
            _AuthField(
              controller: _emailController,
              hint: 'you@example.com',
              icon: AppIcons.email,
              keyboardType: TextInputType.emailAddress,
              action: TextInputAction.done,
              autofillHints: const [AutofillHints.email],
              onSubmitted: (_) => _send(),
            ),
            const SizedBox(height: 20),
            _PrimaryButton(
              label: 'Send reset link',
              loading: auth.isLoading,
              onPressed: _send,
            ),
          ],
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Shared UI
// ═══════════════════════════════════════════════════════════════════════════

class _StepHeading extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool isDark;

  const _StepHeading({
    required this.title,
    required this.subtitle,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                color:
                    isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.3,
              ),
        ),
        const SizedBox(height: 8),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: 15,
            height: 1.45,
            color: isDark
                ? AppTheme.darkTextSecondary
                : AppTheme.lightTextSecondary,
          ),
        ),
      ],
    );
  }
}

/// Shows the email the user is working with and lets them change it in one
/// tap. Without this, a typo in step 1 means backing out of the whole flow.
class _EmailChip extends StatelessWidget {
  final String email;

  /// Null once the address is settled — on the add-password step the user is
  /// already signed in with it, so offering "Change" would imply the session
  /// could be pointed at a different account, which it cannot.
  final VoidCallback? onChange;

  const _EmailChip({required this.email, required this.onChange});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
      decoration: BoxDecoration(
        color: isDark ? AppTheme.darkCard : AppColors.of(context).surfaceSunken,
        borderRadius: AppRadius.mdAll,
        border: Border.all(
          color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder,
        ),
      ),
      child: Row(
        children: [
          Icon(
            AppIcons.email,
            size: 17,
            color:
                isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              email,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w500,
                color: isDark
                    ? AppTheme.darkTextPrimary
                    : AppTheme.lightTextPrimary,
              ),
            ),
          ),
          if (onChange != null)
            TextButton(
              onPressed: onChange,
              style: TextButton.styleFrom(
                minimumSize: Size.zero,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('Change', style: TextStyle(fontSize: 13)),
            ),
        ],
      ),
    );
  }
}

/// A failure, rendered with its recovery action as a real button.
///
/// This widget is why the flow has no dead ends: every [AuthFailure] that
/// knows what the user should do next renders that as something tappable,
/// carrying the email/phone already entered.
class _FailureCard extends StatelessWidget {
  final AuthFailure failure;
  final VoidCallback onDismiss;
  final VoidCallback? onAction;

  const _FailureCard({
    required this.failure,
    required this.onDismiss,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final actionLabel = failure.actionLabel;
    final showAction = onAction != null && actionLabel != null;

    // THE TONE COMES FROM THE CONTAINER, NOT FROM RECOLOURING THE WORDS.
    //
    // Every string in this card used to be painted `errorRed` on a 10%-red
    // wash. Measured against that wash in light mode, #EF4444 lands at
    // 3.14:1 — under the 4.5:1 that WCAG asks of body text, and the body here
    // is 13.5px so none of the large-text exemptions apply. The one paragraph
    // in the whole flow that a user MUST be able to read was the hardest to
    // read, and only in light mode, which is why it survived review on a dark
    // phone.
    //
    // The icon, the border and the tint already say "this went wrong". Setting
    // the text in the normal colour takes it to 14.8:1 light / 17.5:1 dark and
    // costs the card nothing — it is also what EmailVerificationBanner has
    // always done, so the two error surfaces now agree.
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textPrimary =
        isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
      decoration: BoxDecoration(
        color: AppTheme.errorRed.withValues(alpha: 0.10),
        borderRadius: AppRadius.mdAll,
        border: Border.all(color: AppTheme.errorRed.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(AppIcons.info,
                    color: AppTheme.errorRed, size: 19),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      failure.title,
                      style: TextStyle(
                        color: textPrimary,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      failure.message,
                      style: TextStyle(
                        color: textPrimary,
                        fontSize: 13.5,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: Icon(AppIcons.close, size: 17, color: textPrimary),
                onPressed: onDismiss,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                tooltip: 'Dismiss',
              ),
            ],
          ),
          if (showAction) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(
                  foregroundColor: textPrimary,
                  // 30px of left padding put the label a third of the way
                  // across the card, unaligned with every other word in it.
                  padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 6),
                  minimumSize: const Size(0, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  actionLabel,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _InlineSwitch extends StatelessWidget {
  final String question;
  final String actionLabel;
  final VoidCallback onTap;
  final bool isDark;

  const _InlineSwitch({
    required this.question,
    required this.actionLabel,
    required this.onTap,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          question,
          style: TextStyle(
            fontSize: 13.5,
            color: isDark
                ? AppTheme.darkTextSecondary
                : AppTheme.lightTextSecondary,
          ),
        ),
        const SizedBox(width: 6),
        GestureDetector(
          onTap: onTap,
          child: Text(
            actionLabel,
            style: const TextStyle(
              fontSize: 13.5,
              color: AppTheme.primaryAccent,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }
}

class _SmsCostNote extends StatelessWidget {
  final bool isDark;

  const _SmsCostNote({required this.isDark});

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          AppIcons.verified,
          size: 15,
          color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Your number is only used to sign you in and is never shown on your '
            'posts.',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: isDark
                  ? AppTheme.darkTextTertiary
                  : AppTheme.lightTextTertiary,
            ),
          ),
        ),
      ],
    );
  }
}

/// The consent line — with both documents actually reachable.
///
/// It previously named the Terms and the Privacy Policy as plain grey text.
/// Asking someone to agree to two documents while giving them no way to read
/// either is the shape of a form that hopes nobody looks, and on a product
/// that will hold escrow money it is the wrong first impression as well as the
/// wrong posture. Both open in the in-app browser tab, through the same
/// gateway every other legal link in the app uses.
class _LegalFootnote extends StatelessWidget {
  const _LegalFootnote();

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted =
        isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;
    final base = TextStyle(fontSize: 12, height: 1.45, color: muted);
    final link = base.copyWith(
      color: AppTheme.primaryAccent,
      fontWeight: FontWeight.w600,
    );

    return Text.rich(
      TextSpan(
        style: base,
        children: [
          const TextSpan(text: 'By continuing you agree to our '),
          TextSpan(
            text: 'Terms of Service',
            style: link,
            recognizer: TapGestureRecognizer()
              ..onTap = () => openHelp24Url(context, AppUrls.termsOfService),
          ),
          const TextSpan(text: ' and '),
          TextSpan(
            text: 'Privacy Policy',
            style: link,
            recognizer: TapGestureRecognizer()
              ..onTap = () => openHelp24Url(context, AppUrls.privacyPolicy),
          ),
          const TextSpan(text: '.'),
        ],
      ),
      textAlign: TextAlign.center,
    );
  }
}

class _ObscureToggle extends StatelessWidget {
  final bool obscured;
  final bool isDark;
  final VoidCallback onTap;

  const _ObscureToggle({
    required this.obscured,
    required this.isDark,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onTap,
      tooltip: obscured ? 'Show password' : 'Hide password',
      icon: Icon(
        obscured ? AppIcons.hide : AppIcons.show,
        size: 19,
        color: isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
      ),
    );
  }
}

class _AuthButton extends StatelessWidget {
  final String label;
  final IconData icon;
  /// Null shows the option dimmed and untappable (a switched-off method).
  final VoidCallback? onPressed;
  final bool primary;

  const _AuthButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.primary = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final button = Material(
      color: primary
          ? AppTheme.primaryAccent
          : (isDark ? AppTheme.darkCard : AppTheme.lightCard),
      borderRadius: AppRadius.mdAll,
      child: InkWell(
        onTap: onPressed,
        borderRadius: AppRadius.mdAll,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 17),
          decoration: BoxDecoration(
            borderRadius: AppRadius.mdAll,
            border: primary
                ? null
                : Border.all(
                    color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder,
                  ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 21,
                color: primary
                    ? Colors.white
                    : (isDark
                        ? AppTheme.darkTextSecondary
                        : AppTheme.lightTextSecondary),
              ),
              const SizedBox(width: 12),
              Text(
                label,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: primary
                      ? Colors.white
                      : (isDark
                          ? AppTheme.darkTextPrimary
                          : AppTheme.lightTextPrimary),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (onPressed != null) return button;
    return Opacity(opacity: 0.5, child: button);
  }
}

class _AuthField extends StatelessWidget {
  final TextEditingController controller;
  final String hint;

  /// Optional. The first/last name pair leaves it off: two identical person
  /// glyphs side by side label nothing and only add ink, and dropping them
  /// gives each of the two narrow fields back 34dp of text width — which is
  /// what keeps them from reading as cramped on a 360dp screen.
  final IconData? icon;
  final bool obscure;
  final bool autofocus;
  final TextInputType? keyboardType;
  final TextInputAction? action;
  final TextCapitalization textCapitalization;
  final Widget? suffixIcon;
  final List<String>? autofillHints;
  final void Function(String)? onSubmitted;
  final void Function(String)? onChanged;

  const _AuthField({
    required this.controller,
    required this.hint,
    this.icon,
    this.obscure = false,
    this.autofocus = false,
    this.keyboardType,
    this.action,
    this.textCapitalization = TextCapitalization.none,
    this.suffixIcon,
    this.autofillHints,
    this.onSubmitted,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final iconColor =
        isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;
    return TextField(
      controller: controller,
      obscureText: obscure,
      autofocus: autofocus,
      keyboardType: keyboardType,
      textInputAction: action ?? TextInputAction.next,
      textCapitalization: textCapitalization,
      autofillHints: autofillHints,
      onSubmitted: onSubmitted,
      onChanged: onChanged,
      style: TextStyle(
        fontSize: 15.5,
        color: isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary,
      ),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: iconColor, fontSize: 15.5),
        prefixIcon: icon == null
            ? null
            : Padding(
                padding: const EdgeInsets.only(left: 14, right: 10),
                child: Icon(icon, size: 19, color: iconColor),
              ),
        prefixIconConstraints: const BoxConstraints(minWidth: 44, minHeight: 48),
        suffixIcon: suffixIcon,
        filled: true,
        fillColor: isDark ? AppTheme.darkCard : AppTheme.lightCard,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        counterText: '',
        enabledBorder: OutlineInputBorder(
          borderRadius: AppRadius.mdAll,
          borderSide: BorderSide(
            color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: AppRadius.mdAll,
          borderSide: const BorderSide(color: AppTheme.primaryAccent, width: 1.6),
        ),
        border: OutlineInputBorder(borderRadius: AppRadius.mdAll),
      ),
    );
  }
}

class _PrimaryButton extends StatelessWidget {
  final String label;
  final bool loading;

  /// Null disables the button — used where pressing it could only fail.
  final VoidCallback? onPressed;

  const _PrimaryButton({
    required this.label,
    required this.loading,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 54,
      child: ElevatedButton(
        onPressed: loading ? null : onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.primaryAccent,
          foregroundColor: Colors.white,
          // Working is not switched off: it keeps its colour, and the white ring
          // on it can be seen.
          disabledBackgroundColor:
              AppTheme.primaryAccent.withValues(alpha: loading ? 1 : 0.35),
          disabledForegroundColor: Colors.white.withValues(alpha: 0.75),
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
        ),
        child: loading
            ? const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                    strokeWidth: 2.2, color: Colors.white),
              )
            : Text(
                label,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
      ),
    );
  }
}

class _OrLabel extends StatelessWidget {
  const _OrLabel();

  @override
  Widget build(BuildContext context) {
    // Type alone, centred in whitespace — no rules either side.
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textColor =
        isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpace.sm),
      child: Center(
        child: Text(
          'OR',
          style: TextStyle(
            color: textColor,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.0,
          ),
        ),
      ),
    );
  }
}

/// "Continue with Google" per Google's sign-in branding guidance: the official
/// G mark (never redrawn), a white surface in light mode / the dark-scheme
/// surface in dark mode, and balanced 12dp icon-to-label spacing.
///
/// This is the ONE place a vendor name legitimately appears in the UI, and it
/// is required rather than leaked: the button identifies WHICH account the
/// user is about to sign in with, and Google's brand guidelines mandate both
/// the mark and the wording. Hiding it would make the button dishonest.
class _GoogleSignInButton extends StatelessWidget {
  final bool loading;
  final VoidCallback onPressed;

  const _GoogleSignInButton({required this.loading, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surface = isDark ? const Color(0xFF131314) : Colors.white;
    final border = isDark ? const Color(0xFF3C4043) : const Color(0xFFDADCE0);
    final label = isDark ? Colors.white : const Color(0xFF1F1F1F);

    return SizedBox(
      height: 52,
      child: Material(
        color: surface,
        borderRadius: AppRadius.mdAll,
        child: InkWell(
          onTap: loading ? null : onPressed,
          borderRadius: AppRadius.mdAll,
          splashColor: Colors.black.withValues(alpha: 0.04),
          highlightColor: Colors.black.withValues(alpha: 0.02),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: AppRadius.mdAll,
              border: Border.all(color: border),
            ),
            alignment: Alignment.center,
            child: loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const GoogleLogo(size: 20),
                      const SizedBox(width: 12),
                      Text(
                        'Continue with Google',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.1,
                          color: label,
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
