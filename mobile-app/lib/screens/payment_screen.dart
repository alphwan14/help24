import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../utils/one_at_a_time.dart';
import '../models/remote_config.dart';
import '../services/mpesa_service.dart';
import '../services/remote_config_service.dart';
import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/format_utils.dart';
import '../utils/payment_utils.dart';
import '../utils/payment_copy.dart';
import '../utils/mpesa_failure_copy.dart';

// ─── State machine ────────────────────────────────────────────────────────────

enum PaymentState {
  idle,        // User has not clicked Pay
  initiating,  // API call in flight
  stkSent,     // 201 received — prompt on the way (2 s, then auto → awaitingPin)
  awaitingPin, // User must enter M-Pesa PIN (polling running)
  processing,  // PIN entered, waiting for Daraja callback (poll ≥ 4)
  success,     // status = 'paid'
  failed,      // Rejected, cancelled, or API error
  expired,     // 2-minute timeout with no confirmation
}

extension _PaymentStateX on PaymentState {
  /// Terminal: polling must stop and no further transitions are allowed.
  bool get isTerminal =>
      this == PaymentState.success ||
      this == PaymentState.failed ||
      this == PaymentState.expired;

  /// Back-navigation is blocked while a payment is in-flight.
  bool get blocksNav =>
      this == PaymentState.initiating ||
      this == PaymentState.stkSent ||
      this == PaymentState.awaitingPin ||
      this == PaymentState.processing;
}

// ─── PaymentScreen ────────────────────────────────────────────────────────────

class PaymentScreen extends StatefulWidget {
  final String postId;
  final String postTitle;

  /// The job's price as the caller knows it. Only used to decide whether to
  /// ask about Materials Advance; every number shown comes from the quote.
  final double amount;
  final String buyerUserId;

  /// Normalized 254XXXXXXXXX — validated before navigation.
  final String buyerPhone;

  const PaymentScreen({
    super.key,
    required this.postId,
    required this.postTitle,
    required this.amount,
    required this.buyerUserId,
    required this.buyerPhone,
  });

  @override
  State<PaymentScreen> createState() => _PaymentScreenState();
}

class _PaymentScreenState extends State<PaymentScreen>
    with SingleTickerProviderStateMixin {
  // ── State machine ─────────────────────────────────────────────────────────
  PaymentState _state = PaymentState.idle;
  String? _errorMessage;
  String? _mpesaReceipt;
  String? _checkoutRequestId;

  // ── Polling ───────────────────────────────────────────────────────────────
  Timer? _pollTimer;
  Timer? _autoAdvanceTimer;
  int _pollCount = 0;

  /// The polling budget and cadence, served by the backend.
  ///
  /// Defaults are today's compiled values (24 × 5 s ≈ 2 min) and are used
  /// verbatim whenever config is unavailable — see RemoteConfig.defaults. They
  /// are tunable because they track Safaricom's STK prompt lifetime, which is
  /// theirs to change, not ours: when it moves, this must follow within the
  /// hour rather than within a Play review.
  PaymentsTuning get _tuning => RemoteConfigService.instance.config.payments;

  /// After ~20 s of waiting the UI advances AWAITING_PIN → PROCESSING. Derived
  /// from the interval so the meaning ("about twenty seconds") survives a
  /// change to the cadence.
  int get _processingThreshold {
    final polls = (20 / _tuning.pollIntervalSeconds).round();
    return polls < 1 ? 1 : polls;
  }

  // ── Debug panel ───────────────────────────────────────────────────────────
  Map<String, dynamic>? _testStkResult;
  bool _testStkLoading = false;
  final _testPhoneController = TextEditingController(text: '254708374149');

  // ── Animation ─────────────────────────────────────────────────────────────
  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnim;

  // ── The price, from the server ─────────────────────────────────────────────
  /// GET /mpesa/quote. The total, the fee and whether it is a repeat job's
  /// fee all come from here, the same rule the server charges by, so the
  /// M-Pesa prompt can never ask for a different sum than this screen. Pay
  /// stays off until it arrives; if it cannot, the screen says so.
  PaymentQuote? _quote;
  String? _quoteError;

  double get _total => (_quote?.total ?? 0).toDouble();

  // ── Materials Advance (big jobs, verified providers) ────────────────────────
  /// Null until the server says this job qualifies; then the option shows.
  MaterialsAdvanceQuote? _advanceQuote;
  bool _useAdvance = false;

  /// Jobs below this never qualify, so they never ask (mirrors backend advance.ts).
  static const int _advanceMinJob = 10000;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.85, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
    _loadQuote();
    if (widget.amount >= _advanceMinJob) _loadAdvanceQuote();
  }

  Future<void> _loadQuote() async {
    if (_quote != null || _quoteError != null) {
      setState(() {
        _quote = null;
        _quoteError = null;
      });
    }
    try {
      final quote = await MpesaService.fetchQuote(
        postId: widget.postId,
        userId: widget.buyerUserId,
      );
      if (!mounted) return;
      setState(() => _quote = quote);
    } catch (e) {
      debugPrint('[PAYMENT][PaymentSM] quote failed: $e');
      if (!mounted) return;
      setState(() => _quoteError = MpesaFailureCopy.forInitiation(e));
    }
  }

  Future<void> _loadAdvanceQuote() async {
    final quote = await MpesaService.fetchMaterialsAdvanceQuote(
      postId: widget.postId,
      userId: widget.buyerUserId,
    );
    if (!mounted || quote == null || !quote.available) return;
    setState(() => _advanceQuote = quote);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _autoAdvanceTimer?.cancel();
    _pulseController.dispose();
    _testPhoneController.dispose();
    super.dispose();
  }

  // ─── Transitions ──────────────────────────────────────────────────────────

  void _transition(PaymentState next, {String? error, String? receipt}) {
    if (!mounted) return;
    debugPrint('[PaymentSM] ${_state.name} → ${next.name}${error != null ? ' ($error)' : ''}');
    setState(() {
      _state = next;
      if (error != null) _errorMessage = error;
      if (receipt != null) _mpesaReceipt = receipt;
    });
  }

  // ─── Main flow ─────────────────────────────────────────────────────────────

  /// One payment start per job at a time, app-wide ([OneAtATime]): this
  /// screen already swaps the button out before its first await, and the key
  /// also stops a second payment screen for the same job (stacked by a double
  /// tap elsewhere) from starting a second M-Pesa prompt. The server refuses
  /// a second open payment per job as well (migration 151).
  Future<void> _submit() => OneAtATime.run('pay:${widget.postId}', _submitOnce);

  Future<void> _submitOnce() async {
    // Kill switch. Fail-OPEN by construction: this is false only when a fetched
    // config explicitly says payments are off, so an unreachable backend or a
    // fresh install can never disable commerce. The check sits here rather than
    // on the button because a switch flipped while this screen is open should
    // still stop the next attempt.
    if (!RemoteConfigService.instance.paymentsEnabled) {
      _transition(
        PaymentState.failed,
        error: 'Payments are temporarily unavailable. '
            'Please try again shortly. Nothing has been charged.',
      );
      return;
    }

    final quote = _quote;
    if (quote == null || quote.awaitingProvider) return;

    _transition(PaymentState.initiating);

    try {
      final result = await MpesaService.initiatePayment(
        postId: widget.postId,
        buyerUserId: widget.buyerUserId,
        buyerPhone: widget.buyerPhone,
        materialsAdvance: _useAdvance && _advanceQuote != null,
        expectedTotal: quote.total,
      );
      _checkoutRequestId = result.checkoutRequestId;
      debugPrint('[PaymentSM] checkoutRequestId=$_checkoutRequestId');
      // 201 received — STK is on the way.
      _transition(PaymentState.stkSent);
      // Auto-advance to AWAITING_PIN after 2 s so user reads the confirmation.
      _autoAdvanceTimer = Timer(const Duration(seconds: 2), () {
        if (!mounted || _state != PaymentState.stkSent) return;
        _transition(PaymentState.awaitingPin);
      });
      _startPolling();
    } catch (e) {
      // One reading for every start failure — a refusal, a missing number, a
      // dead connection — and never the server's or Daraja's own text.
      debugPrint('[PAYMENT][PaymentSM] start failed: $e');
      _transition(PaymentState.failed, error: MpesaFailureCopy.forInitiation(e));
    }
  }

  // ─── Polling ───────────────────────────────────────────────────────────────

  /// DELIBERATELY a plain Timer, not an [AdaptivePoll].
  ///
  /// Every other repeating fetch in the app parks while offline (see
  /// services/adaptive_poll.dart). This one must not: `_pollCount` is a proxy
  /// for WALL-CLOCK TIME — it drives the AWAITING_PIN → PROCESSING transition
  /// and the hard poll-budget timeout — and the M-Pesa STK prompt on the user's
  /// handset expires on Safaricom's clock, not on ours. Pausing the ticks would
  /// stop our count while the real prompt kept expiring, so the screen would sit
  /// waiting on a deadline that had already passed and then report a state that
  /// never existed. A poll whose ticks measure elapsed time is a timer, not a
  /// refresh. The same reasoning applies to the campaign payment poll in
  /// promote_listing_flow_screen.dart.
  void _startPolling() {
    _pollCount = 0;
    // Captured once for the life of this poll, not read per tick: a config
    // refresh landing mid-payment must not move the deadline the user is
    // already waiting against.
    final tuning = _tuning;
    final processingThreshold = _processingThreshold;
    _pollTimer = Timer.periodic(tuning.pollInterval, (_) async {
      if (!mounted || _state.isTerminal) {
        _pollTimer?.cancel();
        return;
      }

      _pollCount++;

      // Advance from AWAITING_PIN → PROCESSING once enough time has passed.
      if (_pollCount >= processingThreshold &&
          _state == PaymentState.awaitingPin) {
        _transition(PaymentState.processing);
      }

      // Hard timeout.
      if (_pollCount > tuning.pollBudget) {
        _pollTimer?.cancel();
        _transition(PaymentState.expired);
        return;
      }

      try {
        final status = await MpesaService.pollPaymentStatus(widget.postId);
        if (!mounted || _state.isTerminal) return;

        if (status.isPaid) {
          _pollTimer?.cancel();
          _transition(PaymentState.success, receipt: status.mpesaReceipt);
        } else if (status.isFailed) {
          _pollTimer?.cancel();
          debugPrint('[PAYMENT][PaymentSM] failed: ${status.failureReason}');
          _transition(PaymentState.failed,
              error: MpesaFailureCopy.forResult(status.failureReason));
        }
        // isPending → keep polling
      } catch (_) {
        // Network glitch during poll — keep going silently.
      }
    });
  }

  // ─── Retry ────────────────────────────────────────────────────────────────

  void _retry() {
    _pollTimer?.cancel();
    _autoAdvanceTimer?.cancel();
    setState(() {
      _state = PaymentState.idle;
      _errorMessage = null;
      _mpesaReceipt = null;
      _checkoutRequestId = null;
      _pollCount = 0;
      _testStkResult = null;
    });
    // The total may be why it failed (it changed): show the current one.
    _loadQuote();
  }

  // ─── Debug: dev force-success ─────────────────────────────────────────────

  Future<void> _forceSuccess() async {
    debugPrint('[PaymentSM][DEV] force-success postId=${widget.postId}');
    final result = await MpesaService.forceSuccess(widget.postId);
    if (!mounted) return;
    if (result['ok'] == true) {
      _pollTimer?.cancel();
      _transition(PaymentState.success, receipt: 'DEV-FORCED');
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('[DEV] ${result['error'] ?? result['message'] ?? 'Force-success failed'}')),
      );
    }
  }

  // ─── Build ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? AppTheme.darkBackground : AppTheme.lightBackground;
    final textPrimary = isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;
    final textSecondary = isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;

    return PopScope(
      canPop: !_state.blocksNav,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          elevation: 0,
          automaticallyImplyLeading: false,
          leading: _state.blocksNav
              ? null
              : IconButton(
                  icon: Icon(AppIcons.back,
                      size: 20, color: textPrimary),
                  onPressed: () => Navigator.of(context).pop(),
                ),
          title: Text(
            'Secure this service',
            style: TextStyle(
                color: textPrimary, fontWeight: FontWeight.w600, fontSize: 16),
          ),
          centerTitle: true,
        ),
        body: SafeArea(
          child: Stack(
            children: [
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 300),
                switchInCurve: Curves.easeOut,
                switchOutCurve: Curves.easeIn,
                child: _buildBody(isDark, textPrimary, textSecondary),
              ),
              // ⚠️  DEV-only debug overlay — never visible in release builds.
              if (kDebugMode && _state.blocksNav)
                Positioned(
                  bottom: 16,
                  right: 16,
                  child: _DevForceSuccessButton(
                    checkoutRequestId: _checkoutRequestId,
                    onForceSuccess: _forceSuccess,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(bool isDark, Color textPrimary, Color textSecondary) {
    switch (_state) {
      case PaymentState.idle:
        return _IdleView(
          key: const ValueKey('idle'),
          title: widget.postTitle,
          quote: _quote,
          quoteError: _quoteError,
          onRetryQuote: _loadQuote,
          onPay: _submit,
          advanceAmount: _advanceQuote?.advanceAmount,
          useAdvance: _useAdvance,
          onUseAdvanceChanged: (v) => setState(() => _useAdvance = v),
          textPrimary: textPrimary,
          textSecondary: textSecondary,
          isDark: isDark,
        );

      case PaymentState.initiating:
        return _StatusView(
          key: const ValueKey('initiating'),
          icon: AppIcons.escrow,
          iconColor: AppTheme.primaryAccent,
          title: 'Initiating secure payment…',
          subtitle: 'Connecting to M-Pesa. Please wait.',
          showSpinner: true,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        );

      case PaymentState.stkSent:
        return _StatusView(
          key: const ValueKey('stk_sent'),
          icon: AppIcons.stkPrompt,
          iconColor: AppTheme.primaryAccent,
          title: 'STK sent to your phone',
          subtitle: 'A payment prompt is on the way to ${widget.buyerPhone}.',
          showSpinner: true,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        );

      case PaymentState.awaitingPin:
        return _AwaitingPinView(
          key: const ValueKey('awaiting_pin'),
          phone: widget.buyerPhone,
          onCancel: _retry,
          pulseAnim: _pulseAnim,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        );

      case PaymentState.processing:
        return _StatusView(
          key: const ValueKey('processing'),
          icon: AppIcons.pending,
          iconColor: AppTheme.warningOrange,
          title: 'Confirming payment…',
          subtitle: 'Waiting for M-Pesa confirmation. Do not close this screen.',
          showSpinner: true,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        );

      case PaymentState.success:
        return _SuccessView(
          key: const ValueKey('success'),
          total: _total,
          receipt: _mpesaReceipt,
          onDone: () => Navigator.of(context).pop(true),
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        );

      case PaymentState.failed:
        return _FailedView(
          key: const ValueKey('failed'),
          message: _errorMessage ?? 'Payment failed. Please try again.',
          onRetry: _retry,
          onCancel: () => Navigator.of(context).pop(false),
          testPhoneController: _testPhoneController,
          testStkLoading: _testStkLoading,
          testStkResult: _testStkResult,
          onRunTestStk: _runTestStk,
          realTotal: _total,
          textPrimary: textPrimary,
          textSecondary: textSecondary,
          isDark: isDark,
        );

      case PaymentState.expired:
        return _ExpiredView(
          key: const ValueKey('expired'),
          onRetry: _retry,
          onCancel: () => Navigator.of(context).pop(false),
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        );
    }
  }

  // ─── Debug: sandbox test ──────────────────────────────────────────────────

  Future<void> _runTestStk({bool useRealAmount = false}) async {
    final phone = _testPhoneController.text.trim();
    if (phone.isEmpty) return;
    setState(() { _testStkLoading = true; _testStkResult = null; });
    final double amount = useRealAmount ? _total : 1.0;
    final result = await MpesaService.testStk(phone, amount: amount);
    if (mounted) setState(() { _testStkLoading = false; _testStkResult = result; });
  }
}

// ─── Sub-views (each is its own StatelessWidget for clean keys) ───────────────

class _IdleView extends StatelessWidget {
  final String title;

  /// Null while loading, or when it could not be loaded ([quoteError]).
  final PaymentQuote? quote;
  final String? quoteError;
  final VoidCallback onRetryQuote;
  final VoidCallback onPay;

  /// Set when this job qualifies for Materials Advance; null hides the option.
  final int? advanceAmount;
  final bool useAdvance;
  final ValueChanged<bool> onUseAdvanceChanged;
  final Color textPrimary;
  final Color textSecondary;
  final bool isDark;

  const _IdleView({
    super.key,
    required this.title,
    required this.quote,
    required this.quoteError,
    required this.onRetryQuote,
    required this.onPay,
    required this.advanceAmount,
    required this.useAdvance,
    required this.onUseAdvanceChanged,
    required this.textPrimary,
    required this.textSecondary,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final cardBg = isDark ? AppTheme.darkCard : AppTheme.lightCard;
    final borderColor = isDark ? AppTheme.darkBorder : AppTheme.lightBorder;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Service card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: AppRadius.lgAll,
              border: Border.all(color: borderColor),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppTheme.primaryAccent.withValues(alpha: 0.12),
                    borderRadius: AppRadius.mdAll,
                  ),
                  child: const Icon(AppIcons.listing,
                      color: AppTheme.primaryAccent, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                            color: textPrimary,
                            fontWeight: FontWeight.w600,
                            fontSize: 14),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text('Service offering',
                          style: TextStyle(color: textSecondary, fontSize: 12)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Cost breakdown
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: AppRadius.lgAll,
              border: Border.all(color: borderColor),
            ),
            child: _breakdown(),
          ),
          const SizedBox(height: 14),

          // Hire again: nothing to pay until the provider says yes.
          if (quote?.awaitingProvider == true) ...[
            _InfoBanner(
              icon: AppIcons.pending,
              color: AppTheme.warningOrange,
              text: "The provider hasn't accepted this request yet. "
                  "You can pay once they do; we'll let you know.",
              textSecondary: textSecondary,
            ),
            const SizedBox(height: 14),
          ],

          // Materials Advance: offered only when the server said this job
          // qualifies (KES 10,000+, verified provider). Same total either way.
          if (advanceAmount != null) ...[
            _MaterialsAdvanceOption(
              advanceAmount: advanceAmount!,
              value: useAdvance,
              onChanged: onUseAdvanceChanged,
              textPrimary: textPrimary,
              textSecondary: textSecondary,
              background: cardBg,
              border: borderColor,
            ),
            const SizedBox(height: 14),
          ],

          // Info banners
          _InfoBanner(
            icon: AppIcons.device,
            color: AppTheme.primaryAccent,
            text: 'An M-Pesa prompt will be sent to your registered number to authorise this payment.',
            textSecondary: textSecondary,
          ),
          const SizedBox(height: 10),
          _InfoBanner(
            icon: AppIcons.locked,
            color: AppTheme.successGreen,
            text: useAdvance && advanceAmount != null
                ? 'Help24 holds your payment. ${formatPriceDisplay(advanceAmount!.toDouble())} goes to your provider only when you tap Send materials money; the rest is released when you approve the work.'
                : 'Your payment is held securely and only released when the job is completed.',
            textSecondary: textSecondary,
          ),
          const SizedBox(height: 28),

          // Pay button
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: _payable ? onPay : null,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.primaryAccent,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                    borderRadius: AppRadius.mdAll),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(AppIcons.escrow, size: 18),
                  const SizedBox(width: 8),
                  Text(
                    _payable
                        ? 'Pay ${formatPriceDisplay(quote!.total.toDouble())} Securely'
                        : 'Pay Securely',
                    style: const TextStyle(
                        fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Center(
            child: Text('Payment protected with M-Pesa',
                style: TextStyle(color: textSecondary, fontSize: 12)),
          ),
        ],
      ),
    );
  }

  /// Pay is on only with the server's numbers in hand and nobody to wait for.
  bool get _payable => quote != null && !quote!.awaitingProvider;

  /// The job, the fee and the total, all from the quote. While it loads, the
  /// rows wait; if it failed, the reason and a retry take their place. Never
  /// a number this screen worked out itself.
  Widget _breakdown() {
    final q = quote;
    if (q == null && quoteError != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(quoteError!,
              style: TextStyle(color: textPrimary, fontSize: 14, height: 1.45)),
          const SizedBox(height: AppSpace.sm),
          TextButton(onPressed: onRetryQuote, child: const Text('Try again')),
        ],
      );
    }
    if (q == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: AppSpace.md),
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2.5),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _BreakdownRow(
          label: 'Service cost',
          value: formatPriceDisplay(q.jobAmount.toDouble()),
          textPrimary: textPrimary,
          textSecondary: textSecondary,
        ),
        const SizedBox(height: AppSpace.md),
        _BreakdownRow(
          label: 'Payment protection',
          value: formatPriceDisplay(q.fee.toDouble()),
          textPrimary: textSecondary,
          textSecondary: textSecondary,
          isSmall: true,
          tooltip: q.isRepeat ? repeatFeeRuleText : feeRuleText,
        ),
        // A repeat job says why its fee is lower, and by how much. Both
        // numbers are the server's; the normal fee is worked out here only
        // from a backend too old to send it.
        if (q.isRepeat) ...[
          const SizedBox(height: AppSpace.sm),
          Text(
            'Repeat job with this provider: '
            '${formatPriceDisplay(q.fee.toDouble())} instead of '
            '${formatPriceDisplay((q.standardFee ?? calculatePlatformFee(q.jobAmount.toDouble())).toDouble())}.',
            style: const TextStyle(
                color: AppTheme.successGreen, fontSize: 12.5, height: 1.4),
          ),
        ],
        // Whitespace, not a rule, sets the total apart.
        const SizedBox(height: AppSpace.xl),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('Total to secure',
                style: TextStyle(
                    color: textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w700)),
            Text(
              formatPriceDisplay(q.total.toDouble()),
              style: const TextStyle(
                  color: AppTheme.successGreen,
                  fontSize: 20,
                  fontWeight: FontWeight.w800),
            ),
          ],
        ),
      ],
    );
  }
}

/// The Materials Advance choice on a big job. Plain type and a switch: the
/// customer decides now whether part of the job can go to the provider early,
/// and sends it later, from the job, when the provider is ready to buy.
class _MaterialsAdvanceOption extends StatelessWidget {
  final int advanceAmount;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Color textPrimary;
  final Color textSecondary;
  final Color background;
  final Color border;

  const _MaterialsAdvanceOption({
    required this.advanceAmount,
    required this.value,
    required this.onChanged,
    required this.textPrimary,
    required this.textSecondary,
    required this.background,
    required this.border,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      toggled: value,
      label: 'Materials Advance',
      child: InkWell(
        borderRadius: AppRadius.lgAll,
        onTap: () => onChanged(!value),
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
          decoration: BoxDecoration(
            color: background,
            borderRadius: AppRadius.lgAll,
            border: Border.all(color: border),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Materials Advance',
                        style: TextStyle(
                            color: textPrimary,
                            fontWeight: FontWeight.w600,
                            fontSize: 14)),
                    const SizedBox(height: 4),
                    Text(
                      MaterialsAdvanceCopy.checkoutLine(advanceAmount),
                      style: TextStyle(
                          color: textSecondary, fontSize: 12.5, height: 1.4),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(value: value, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}

// Generic status view (initiating, stk_sent, processing)
class _StatusView extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final bool showSpinner;
  final Color textPrimary;
  final Color textSecondary;

  const _StatusView({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.showSpinner,
    required this.textPrimary,
    required this.textSecondary,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(26),
              decoration: BoxDecoration(
                color: iconColor.withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: iconColor, size: 48),
            ),
            const SizedBox(height: 28),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 20),
            ),
            const SizedBox(height: 10),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: textSecondary, fontSize: 14, height: 1.5),
            ),
            if (showSpinner) ...[
              const SizedBox(height: 32),
              SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                    strokeWidth: 2.5, color: iconColor),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// Awaiting PIN — distinct because it has a pulsing phone + cancel button
class _AwaitingPinView extends StatelessWidget {
  final String phone;
  final VoidCallback onCancel;
  final Animation<double> pulseAnim;
  final Color textPrimary;
  final Color textSecondary;

  const _AwaitingPinView({
    super.key,
    required this.phone,
    required this.onCancel,
    required this.pulseAnim,
    required this.textPrimary,
    required this.textSecondary,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          ScaleTransition(
            scale: pulseAnim,
            child: Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: AppTheme.primaryAccent.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: const Icon(AppIcons.device,
                  color: AppTheme.primaryAccent, size: 52),
            ),
          ),
          const SizedBox(height: 28),
          Text(
            'Enter Your M-Pesa PIN',
            style: TextStyle(
                color: textPrimary,
                fontWeight: FontWeight.w700,
                fontSize: 22),
          ),
          const SizedBox(height: 12),
          Text(
            'An M-Pesa prompt was sent to $phone.\nEnter your PIN on your phone to complete the payment.',
            textAlign: TextAlign.center,
            style: TextStyle(color: textSecondary, fontSize: 14, height: 1.55),
          ),
          const SizedBox(height: 32),
          const SizedBox(
            width: 26,
            height: 26,
            child: CircularProgressIndicator(
                strokeWidth: 2.5, color: AppTheme.primaryAccent),
          ),
          const SizedBox(height: 10),
          Text('Waiting for your PIN…',
              style: TextStyle(color: textSecondary, fontSize: 13)),
          const SizedBox(height: 48),
          TextButton(
            onPressed: onCancel,
            child: const Text('Cancel',
                style: TextStyle(color: AppTheme.errorRed, fontSize: 14)),
          ),
        ],
      ),
    );
  }
}

// Success view with escrow badge
class _SuccessView extends StatelessWidget {
  final double total;
  final String? receipt;
  final VoidCallback onDone;
  final Color textPrimary;
  final Color textSecondary;

  const _SuccessView({
    super.key,
    required this.total,
    required this.receipt,
    required this.onDone,
    required this.textPrimary,
    required this.textSecondary,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: AppTheme.successGreen.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: const Icon(AppIcons.successFilled,
                color: AppTheme.successGreen, size: 56),
          ),
          const SizedBox(height: 28),
          Text(
            'Payment Secured',
            style: TextStyle(
                color: textPrimary,
                fontWeight: FontWeight.w700,
                fontSize: 22),
          ),
          const SizedBox(height: 12),
          Text(
            '${formatPriceDisplay(total)} is held safely by Help24.\nIt is released to the provider when you approve the completed job.',
            textAlign: TextAlign.center,
            style: TextStyle(color: textSecondary, fontSize: 14, height: 1.55),
          ),

          // Escrow badge
          const SizedBox(height: 20),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: AppTheme.successGreen.withValues(alpha: 0.1),
              borderRadius: AppRadius.mdAll,
              border: Border.all(
                  color: AppTheme.successGreen.withValues(alpha: 0.3)),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(AppIcons.escrow,
                    size: 15, color: AppTheme.successGreen),
                SizedBox(width: 8),
                Text(
                  'Payment Protected',
                  style: TextStyle(
                      color: AppTheme.successGreen,
                      fontWeight: FontWeight.w700,
                      fontSize: 13),
                ),
              ],
            ),
          ),

          // Receipt
          if (receipt != null) ...[
            const SizedBox(height: 10),
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: AppTheme.successGreen.withValues(alpha: 0.06),
                borderRadius: AppRadius.mdAll,
                border: Border.all(
                    color: AppTheme.successGreen.withValues(alpha: 0.2)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(AppIcons.receipt,
                      size: 14, color: AppTheme.successGreen),
                  const SizedBox(width: 8),
                  Text(
                    'Receipt: $receipt',
                    style: const TextStyle(
                        color: AppTheme.successGreen,
                        fontWeight: FontWeight.w600,
                        fontSize: 12),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 48),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: onDone,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.successGreen,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                    borderRadius: AppRadius.mdAll),
              ),
              child: const Text('Done',
                  style:
                      TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
            ),
          ),
        ],
      ),
    );
  }
}

// Failed view
class _FailedView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  final VoidCallback onCancel;
  final TextEditingController testPhoneController;
  final bool testStkLoading;
  final Map<String, dynamic>? testStkResult;
  final void Function({bool useRealAmount}) onRunTestStk;
  final double realTotal;
  final Color textPrimary;
  final Color textSecondary;
  final bool isDark;

  const _FailedView({
    super.key,
    required this.message,
    required this.onRetry,
    required this.onCancel,
    required this.testPhoneController,
    required this.testStkLoading,
    required this.testStkResult,
    required this.onRunTestStk,
    required this.realTotal,
    required this.textPrimary,
    required this.textSecondary,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final cardBg = isDark ? AppTheme.darkCard : AppTheme.lightCard;
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: AppTheme.errorRed.withValues(alpha: 0.1),
              shape: BoxShape.circle,
            ),
            child: const Icon(AppIcons.error,
                color: AppTheme.errorRed, size: 56),
          ),
          const SizedBox(height: 24),
          Text('Payment Failed',
              style: TextStyle(
                  color: textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 22)),
          const SizedBox(height: 12),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
                color: textSecondary, fontSize: 14, height: 1.55),
          ),
          const SizedBox(height: 36),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: onRetry,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.primaryAccent,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                    borderRadius: AppRadius.mdAll),
              ),
              child: const Text('Try Again',
                  style:
                      TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
            ),
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: onCancel,
            child: Text('Cancel',
                style: TextStyle(color: textSecondary, fontSize: 14)),
          ),

          // Debug panel — sandbox only
          if (kDebugMode) ...[
            const SizedBox(height: AppSpace.xxxl),
            Text('DEBUG: Sandbox STK test',
                style: TextStyle(
                    color: textSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w600)),
            const SizedBox(height: 10),
            TextField(
              controller: testPhoneController,
              keyboardType: TextInputType.phone,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                labelText: 'Phone (254XXXXXXXXX)',
                labelStyle: TextStyle(fontSize: 12, color: textSecondary),
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: testStkLoading ? null : () => onRunTestStk(),
                    icon: testStkLoading
                        ? const SizedBox(width: 12, height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(AppIcons.devTestSmall, size: 14),
                    label: const Text('Test KES 1',
                        style: TextStyle(fontSize: 11)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: testStkLoading
                        ? null
                        : () => onRunTestStk(useRealAmount: true),
                    icon: testStkLoading
                        ? const SizedBox(width: 12, height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(AppIcons.devTestReal, size: 14),
                    label: Text('Test ${formatPriceDisplay(realTotal)}',
                        style: const TextStyle(fontSize: 11)),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppTheme.warningOrange,
                      side: const BorderSide(color: AppTheme.warningOrange),
                    ),
                  ),
                ),
              ],
            ),
            if (testStkResult != null) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: AppRadius.mdAll,
                ),
                child: SelectableText(
                  testStkResult.toString(),
                  style: const TextStyle(
                      fontFamily: 'monospace', fontSize: 11, height: 1.5),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

// Expired view
class _ExpiredView extends StatelessWidget {
  final VoidCallback onRetry;
  final VoidCallback onCancel;
  final Color textPrimary;
  final Color textSecondary;

  const _ExpiredView({
    super.key,
    required this.onRetry,
    required this.onCancel,
    required this.textPrimary,
    required this.textSecondary,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: AppTheme.warningOrange.withValues(alpha: 0.1),
              shape: BoxShape.circle,
            ),
            child: const Icon(AppIcons.expired,
                color: AppTheme.warningOrange, size: 56),
          ),
          const SizedBox(height: 28),
          Text('Payment Expired',
              style: TextStyle(
                  color: textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 22)),
          const SizedBox(height: 12),
          Text(
            'The M-Pesa prompt timed out. If you were charged, check your M-Pesa messages and contact support.',
            textAlign: TextAlign.center,
            style: TextStyle(color: textSecondary, fontSize: 14, height: 1.55),
          ),
          const SizedBox(height: 48),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: onRetry,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.primaryAccent,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                    borderRadius: AppRadius.mdAll),
              ),
              child: const Text('Try Again',
                  style:
                      TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
            ),
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: onCancel,
            child: Text('Cancel',
                style: TextStyle(color: textSecondary, fontSize: 14)),
          ),
        ],
      ),
    );
  }
}

// ─── Shared small widgets ──────────────────────────────────────────────────────

class _InfoBanner extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;
  final Color textSecondary;

  const _InfoBanner({
    required this.icon,
    required this.color,
    required this.text,
    required this.textSecondary,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: AppRadius.mdAll,
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, color: color, size: 20),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(text,
                style:
                    TextStyle(color: textSecondary, fontSize: 13, height: 1.45)),
          ),
        ],
      ),
    );
  }
}

// ⚠️  DEV ONLY — force-success overlay button (kDebugMode gate in parent).
// This widget is compiled away in release mode by the `if (kDebugMode)` guard.
class _DevForceSuccessButton extends StatelessWidget {
  final String? checkoutRequestId;
  final VoidCallback onForceSuccess;

  const _DevForceSuccessButton({
    required this.checkoutRequestId,
    required this.onForceSuccess,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (checkoutRequestId != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black87,
              borderRadius: AppRadius.smAll,
            ),
            child: Text(
              'CKO: ${checkoutRequestId!.length > 20 ? '${checkoutRequestId!.substring(0, 20)}…' : checkoutRequestId!}',
              style: const TextStyle(
                  color: Colors.amber, fontFamily: 'monospace', fontSize: 10),
            ),
          ),
        const SizedBox(height: 6),
        ElevatedButton.icon(
          onPressed: onForceSuccess,
          icon: const Icon(AppIcons.devHarness, size: 14),
          label: const Text('Force Success (DEV)', style: TextStyle(fontSize: 11)),
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.deepPurple,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            shape: RoundedRectangleBorder(borderRadius: AppRadius.smAll),
          ),
        ),
      ],
    );
  }
}

class _BreakdownRow extends StatelessWidget {
  final String label;
  final String value;
  final Color textPrimary;
  final Color textSecondary;
  final bool isSmall;
  final String? tooltip;

  const _BreakdownRow({
    required this.label,
    required this.value,
    required this.textPrimary,
    required this.textSecondary,
    this.isSmall = false,
    this.tooltip,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                  color: textPrimary, fontSize: isSmall ? 13 : 14),
            ),
            if (tooltip != null) ...[
              const SizedBox(width: 4),
              Tooltip(
                message: tooltip!,
                child: Icon(AppIcons.info,
                    size: 13, color: textSecondary),
              ),
            ],
          ],
        ),
        Text(
          value,
          style: TextStyle(
            color: textPrimary,
            fontSize: isSmall ? 13 : 14,
            fontWeight: isSmall ? FontWeight.w400 : FontWeight.w600,
          ),
        ),
      ],
    );
  }
}
