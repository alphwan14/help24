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
import '../utils/phone_utils.dart';
import '../widgets/fade_swap.dart';
import '../widgets/pay_carrier.dart';

// ─── State machine ────────────────────────────────────────────────────────────

enum PaymentState {
  idle,        // User has not clicked Pay
  initiating,  // API call in flight
  stkSent,     // 201 received — prompt on the way (2 s, then Cancel is offered)
  awaitingPin, // User must enter M-Pesa PIN (polling running)
  processing,  // ~20 s without an answer. A clock, not a signal (poll ≥ 4)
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

/// ONE PAGE FOR THE WHOLE PAYMENT.
///
/// What is being paid for, and how much, stays where it is from the first look
/// to the receipt. Only the button and the line under it change ([PayCarrier],
/// [PayWords]). It used to be seven different pages, and the amount was on none
/// of the ones shown while the money was moving.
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
    @visibleForTesting this.fetchQuote = MpesaService.fetchQuote,
    @visibleForTesting this.fetchAdvance =
        MpesaService.fetchMaterialsAdvanceQuote,
    @visibleForTesting this.startPayment = MpesaService.initiatePayment,
    @visibleForTesting this.pollStatus = MpesaService.pollPaymentStatus,
  });

  final Future<PaymentQuote> Function(
      {required String postId, required String userId}) fetchQuote;
  final Future<MaterialsAdvanceQuote?> Function(
      {required String postId, required String userId}) fetchAdvance;
  final Future<PaymentInitResult> Function({
    required String postId,
    required String buyerUserId,
    required String buyerPhone,
    bool materialsAdvance,
    int? expectedTotal,
  }) startPayment;
  final Future<PaymentStatusResult> Function(String postId) pollStatus;

  @override
  State<PaymentScreen> createState() => _PaymentScreenState();
}

class _PaymentScreenState extends State<PaymentScreen> {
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

  // ── The price, from the server ─────────────────────────────────────────────
  /// GET /mpesa/quote. The total, the fee and whether it is a repeat job's
  /// fee all come from here, the same rule the server charges by, so the
  /// M-Pesa prompt can never ask for a different sum than this screen. Pay
  /// stays off until it arrives; if it cannot, the screen says so.
  PaymentQuote? _quote;
  String? _quoteError;

  /// Which attempt this is. An answer about an earlier one that failed must
  /// not end the one now running.
  int _attempt = 0;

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
      final quote = await widget.fetchQuote(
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

  /// The total may be why it failed (it changed), so read it again, without
  /// taking the price off the page or the button away. Paying meanwhile is
  /// safe: the server refuses a total that is no longer right.
  Future<void> _requote() async {
    if (_quote == null) return _loadQuote();
    try {
      final quote = await widget.fetchQuote(
        postId: widget.postId,
        userId: widget.buyerUserId,
      );
      // Never under a payment already moving, or one that went through: the
      // amount on the page is the one that was agreed to.
      if (!mounted ||
          _state.blocksNav ||
          _state == PaymentState.success) {
        return;
      }
      setState(() => _quote = quote);
    } catch (e) {
      debugPrint('[PAYMENT][PaymentSM] requote failed: $e');
    }
  }

  Future<void> _loadAdvanceQuote() async {
    final quote = await widget.fetchAdvance(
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
    if (next == PaymentState.failed || next == PaymentState.expired) {
      unawaited(_requote());
    }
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

    // This may be a second attempt, straight from the page the first one left.
    _pollTimer?.cancel();
    _autoAdvanceTimer?.cancel();
    _attempt++;
    _errorMessage = null;
    _mpesaReceipt = null;
    _checkoutRequestId = null;
    _testStkResult = null;
    _transition(PaymentState.initiating);

    try {
      final result = await widget.startPayment(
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
      // Cancel appears after 2 s, once the prompt has had time to arrive.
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
    final attempt = _attempt;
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
        final status = await widget.pollStatus(widget.postId);
        if (!mounted || _state.isTerminal) return;

        if (status.isPaid) {
          _pollTimer?.cancel();
          _transition(PaymentState.success, receipt: status.mpesaReceipt);
        } else if (status.isFailed && attempt == _attempt) {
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

  // ─── Cancel ───────────────────────────────────────────────────────────────

  /// Stop waiting. The prompt on the phone is M-Pesa's and closes there.
  void _cancel() {
    // It fades out, and a tap on a fading Cancel must not undo what replaced it.
    if (_state != PaymentState.awaitingPin) return;
    _pollTimer?.cancel();
    _autoAdvanceTimer?.cancel();
    _attempt++;
    setState(() {
      _state = PaymentState.idle;
      _errorMessage = null;
      _mpesaReceipt = null;
      _checkoutRequestId = null;
      _pollCount = 0;
      _testStkResult = null;
    });
    unawaited(_requote());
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
              _buildBody(isDark, textPrimary, textSecondary),
              // ⚠️  DEV-only debug overlay — never visible in release builds.
              if (kDebugMode && _state.blocksNav)
                Positioned(
                  top: 8,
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
    final held = _state == PaymentState.success;
    final open = !_state.blocksNav && !held;
    final details = Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Details(
            title: widget.postTitle,
            quote: _quote,
            quoteError: _quoteError,
            onRetryQuote: _loadQuote,
            held: held,
            advanceAmount: _advanceQuote?.advanceAmount,
            useAdvance: _useAdvance,
            advanceLocked: !open,
            onUseAdvanceChanged: (v) => setState(() => _useAdvance = v),
            textPrimary: textPrimary,
            textSecondary: textSecondary,
            isDark: isDark,
          ),
          if (kDebugMode && _state == PaymentState.failed)
            _DebugStkPanel(
              phone: _testPhoneController,
              loading: _testStkLoading,
              result: _testStkResult,
              onRun: _runTestStk,
              realTotal: _total,
              textSecondary: textSecondary,
              background: isDark ? AppTheme.darkCard : AppTheme.lightCard,
            ),
        ],
      ),
    );
    final foot = _buildFoot(held: held, open: open);
    return LayoutBuilder(builder: (context, box) {
      final footHeight = PayCarrier.heightOf(context) +
          PayWords.heightOf(context) +
          _actionHeight +
          32;
      // A phone on its side has no room for a foot that stays put.
      if (box.maxHeight < footHeight + 160) {
        return SingleChildScrollView(child: Column(children: [details, foot]));
      }
      return Column(
        children: [
          Expanded(child: SingleChildScrollView(child: details)),
          // It outgrows this only with very large text and a long reason.
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: box.maxHeight * 0.8),
            child: SingleChildScrollView(child: foot),
          ),
        ],
      );
    });
  }

  static const double _actionHeight = 48;

  /// The part that changes: the button, what is happening, and what can be
  /// done about it.
  Widget _buildFoot({required bool held, required bool open}) {
    final quote = _quote;
    final phone = localPhone(widget.buyerPhone);
    final advance = _useAdvance && _advanceQuote != null;
    final awaiting = quote?.awaitingProvider ?? false;
    final (String title, String? detail) = switch (_state) {
      PaymentState.idle when awaiting => (
          PayCopy.notYetTitle,
          PayCopy.notYetDetail,
        ),
      PaymentState.idle => (
          PayCopy.readyTitle(advance: advance),
          PayCopy.readyDetail(phone),
        ),
      PaymentState.initiating => (
          PayCopy.contactingTitle,
          PayCopy.contactingDetail,
        ),
      PaymentState.stkSent || PaymentState.awaitingPin => (
          PayCopy.pinTitle,
          PayCopy.pinDetail(phone),
        ),
      PaymentState.processing => (
          PayCopy.waitingTitle,
          PayCopy.waitingDetail(phone),
        ),
      PaymentState.success => (
          PayCopy.heldTitle(advance: advance),
          _mpesaReceipt == null ? null : PayCopy.heldDetail(_mpesaReceipt!),
        ),
      PaymentState.failed => (
          _errorMessage ?? MpesaFailureCopy.notCompleted,
          null,
        ),
      PaymentState.expired => (PayCopy.expiredTitle, PayCopy.expiredDetail),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          PayCarrier(
            phase: held
                ? PayPhase.held
                : open
                    ? PayPhase.ready
                    : PayPhase.working,
            label: held
                ? PayCopy.held(_total)
                : quote == null
                    ? 'Pay'
                    : PayCopy.button(_total),
            onPay: quote == null || awaiting ? null : _submit,
          ),
          const SizedBox(height: AppSpace.md),
          PayWords(
            title: title,
            detail: detail,
            problem: _state == PaymentState.failed,
          ),
          // Its place is kept, so the button does not move when it appears.
          SizedBox(
            height: _actionHeight,
            width: double.infinity,
            child: FadeSwap(
              subject: _state,
              child: switch (_state) {
                PaymentState.awaitingPin => TextButton(
                    key: const ValueKey('cancel'),
                    onPressed: _cancel,
                    child: const Text('Cancel'),
                  ),
                PaymentState.success => FilledButton(
                    key: const ValueKey('done'),
                    onPressed: () => Navigator.of(context).pop(true),
                    child: const Text('Done'),
                  ),
                _ => const SizedBox.shrink(key: ValueKey('none')),
              },
            ),
          ),
        ],
      ),
    );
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

// ─── What is being paid for ───────────────────────────────────────────────────

class _Details extends StatelessWidget {
  final String title;

  /// Null while loading, or when it could not be loaded ([quoteError]).
  final PaymentQuote? quote;
  final String? quoteError;
  final VoidCallback onRetryQuote;

  /// The money has arrived, so the total is no longer something to do.
  final bool held;

  /// Set when this job qualifies for Materials Advance; null hides the option.
  final int? advanceAmount;
  final bool useAdvance;

  /// Part of what was agreed, once the payment has started.
  final bool advanceLocked;
  final ValueChanged<bool> onUseAdvanceChanged;
  final Color textPrimary;
  final Color textSecondary;
  final bool isDark;

  const _Details({
    required this.title,
    required this.quote,
    required this.quoteError,
    required this.onRetryQuote,
    required this.held,
    required this.advanceAmount,
    required this.useAdvance,
    required this.advanceLocked,
    required this.onUseAdvanceChanged,
    required this.textPrimary,
    required this.textSecondary,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final cardBg = isDark ? AppTheme.darkCard : AppTheme.lightCard;
    final borderColor = isDark ? AppTheme.darkBorder : AppTheme.lightBorder;

    return Column(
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

        // Materials Advance: offered only when the server said this job
        // qualifies (KES 10,000+, verified provider). Same total either way.
        if (advanceAmount != null) ...[
          const SizedBox(height: 14),
          IgnorePointer(
            ignoring: advanceLocked,
            child: _MaterialsAdvanceOption(
              advanceAmount: advanceAmount!,
              value: useAdvance,
              onChanged: onUseAdvanceChanged,
              textPrimary: textPrimary,
              textSecondary: textSecondary,
              background: cardBg,
              border: borderColor,
            ),
          ),
        ],
      ],
    );
  }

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
          children: [
            Expanded(
              child: Text(held ? 'Total secured' : 'Total to secure',
                  style: TextStyle(
                      color: textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w700)),
            ),
            const SizedBox(width: AppSpace.sm),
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

/// ⚠️  DEV ONLY: a KES 1 prompt from the sandbox, under a failed payment.
class _DebugStkPanel extends StatelessWidget {
  final TextEditingController phone;
  final bool loading;
  final Map<String, dynamic>? result;
  final void Function({bool useRealAmount}) onRun;
  final double realTotal;
  final Color textSecondary;
  final Color background;

  const _DebugStkPanel({
    required this.phone,
    required this.loading,
    required this.result,
    required this.onRun,
    required this.realTotal,
    required this.textSecondary,
    required this.background,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const SizedBox(height: AppSpace.xxxl),
        Text('DEBUG: Sandbox STK test',
            style: TextStyle(
                color: textSecondary,
                fontSize: 11,
                fontWeight: FontWeight.w600)),
        const SizedBox(height: 10),
        TextField(
          controller: phone,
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
                onPressed: loading ? null : () => onRun(),
                icon: loading
                    ? const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(AppIcons.devTestSmall, size: 14),
                label: const Text('Test KES 1', style: TextStyle(fontSize: 11)),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: loading ? null : () => onRun(useRealAmount: true),
                icon: loading
                    ? const SizedBox(
                        width: 12,
                        height: 12,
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
        if (result != null) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: background,
              borderRadius: AppRadius.mdAll,
            ),
            child: SelectableText(
              result.toString(),
              style: const TextStyle(
                  fontFamily: 'monospace', fontSize: 11, height: 1.5),
            ),
          ),
        ],
      ],
    );
  }
}

// ─── Shared small widgets ──────────────────────────────────────────────────────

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
      children: [
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                      color: textPrimary, fontSize: isSmall ? 13 : 14),
                ),
              ),
              if (tooltip != null) ...[
                const SizedBox(width: 4),
                Tooltip(
                  message: tooltip!,
                  child: Icon(AppIcons.info, size: 13, color: textSecondary),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: AppSpace.sm),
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
