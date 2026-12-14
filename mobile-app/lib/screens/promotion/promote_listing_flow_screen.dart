import 'dart:async';
import 'package:flutter/material.dart';
import '../../theme/app_icons.dart';
import '../../models/post_model.dart';
import '../../models/promotion_models.dart';
import '../../models/remote_config.dart';
import '../../services/post_service.dart';
import '../../services/promotion_service.dart';
import '../../services/remote_config_service.dart';
import '../../theme/app_theme.dart';
import '../../theme/tokens.dart';
import '../../utils/error_mapper.dart';
import '../../utils/mpesa_failure_copy.dart';

/// The one-minute "Promote Business" flow:
///   Choose listing → Choose package → Review → Pay with M-Pesa → live.
/// Payment is an STK push with the PaymentScreen-style poll loop; the
/// campaign activates automatically (or enters review) on confirmation.
class PromoteListingFlowScreen extends StatefulWidget {
  final String uid;
  const PromoteListingFlowScreen({super.key, required this.uid});

  @override
  State<PromoteListingFlowScreen> createState() => _PromoteListingFlowScreenState();
}

enum _PayPhase { idle, sending, awaitingPin, success, failed }

class _PromoteListingFlowScreenState extends State<PromoteListingFlowScreen> {
  int _step = 0;

  List<PostModel>? _offers;
  String? _offersError;
  PostModel? _selectedPost;

  List<PromotionPackage>? _packages;
  String? _packagesError;
  PromotionPackage? _selectedPackage;

  // Checkout
  _PayPhase _phase = _PayPhase.idle;
  String _payMessage = '';
  String? _campaignStatus;
  Timer? _pollTimer;

  /// The campaign this checkout created, for "<post>:<package>". A retry
  /// pays THIS campaign again instead of creating another: every retry used
  /// to create a new campaign, which the server cannot see as a repeat, so a
  /// prompt that was slow to arrive plus a retry could charge twice (audit
  /// 2026-12-14). Per campaign, the server already refuses a second prompt
  /// while one is pending.
  String? _campaignId;
  String? _campaignFor;
  int _polls = 0;

  /// Same served budget the escrow payment loop uses (defaults 24 × 5 s ≈ 2
  /// min). One knob for both loops, deliberately: they are both waiting on the
  /// same Safaricom STK prompt, and they previously drifted as two independent
  /// copies of the same magic numbers.
  PaymentsTuning get _tuning => RemoteConfigService.instance.config.payments;

  @override
  void initState() {
    super.initState();
    _loadOffers();
    _loadPackages();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadOffers() async {
    try {
      final mine = await PostService.getMyPosts(widget.uid);
      if (!mounted) return;
      setState(() {
        _offers = mine
            .where((p) => p.type == PostType.offer && p.status == 'open')
            .toList();
        _offersError = null;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _offersError =
            ErrorMapper.toMessage(e, context: ErrorContext.loadContent));
      }
    }
  }

  Future<void> _loadPackages() async {
    try {
      final packages = await PromotionService.fetchPackages();
      if (!mounted) return;
      setState(() {
        _packages = packages;
        _packagesError = null;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _packagesError =
            ErrorMapper.toMessage(e, context: ErrorContext.loadContent));
      }
    }
  }

  // ── Checkout ────────────────────────────────────────────────────────────────

  Future<void> _payNow() async {
    final post = _selectedPost;
    final pkg = _selectedPackage;
    if (post == null || pkg == null) return;

    // Kill switch — fail-open, same contract as the escrow payment path.
    if (!RemoteConfigService.instance.promotionsEnabled) {
      setState(() {
        _phase = _PayPhase.failed;
        _payMessage = 'Promotions are temporarily unavailable. '
            'Please try again shortly. Nothing has been charged.';
      });
      return;
    }

    setState(() {
      _phase = _PayPhase.sending;
      _payMessage = 'Setting up your promotion…';
    });

    final checkoutKey = '${post.id}:${pkg.id}';
    try {
      final existing = _campaignFor == checkoutKey ? _campaignId : null;
      final String campaignId;
      if (existing != null) {
        campaignId = existing;
        // A retry: if the earlier prompt is still pending, or was paid after
        // all, wait for it instead of asking the phone for the money again.
        final status = await PromotionService.paymentStatus(campaignId: campaignId, userId: widget.uid)
            .catchError((Object _) => const <String, dynamic>{});
        final payment = status['payment_status']?.toString();
        final campaignStatus = status['campaign_status']?.toString();
        final alreadyMoving = payment == 'pending' ||
            payment == 'paid' ||
            (campaignStatus != null && campaignStatus != 'awaiting_payment');
        if (!alreadyMoving) {
          await PromotionService.payCampaign(campaignId: campaignId, userId: widget.uid);
        }
      } else {
        final campaign = await PromotionService.createCampaign(
          userId: widget.uid,
          postId: post.id,
          packageId: pkg.id,
        );
        _campaignId = campaign.id;
        _campaignFor = checkoutKey;
        campaignId = campaign.id;
        // The server's reply is Daraja's CustomerMessage ("Success. Request
        // accepted for processing") — integrator text, so it is not shown.
        await PromotionService.payCampaign(
          campaignId: campaignId,
          userId: widget.uid,
        );
      }
      if (!mounted) return;
      setState(() {
        _phase = _PayPhase.awaitingPin;
        _payMessage = 'Waiting for M-Pesa to confirm your payment…';
      });
      _polls = 0;
      // Deliberately a plain Timer, not an AdaptivePoll: `_polls` counts against
      // the poll budget as a wall-clock proxy for the STK prompt's own expiry,
      // so these ticks must keep running even offline. See the longer note on
      // PaymentScreen._startPolling.
      //
      // Budget captured for the life of this payment: a config refresh landing
      // mid-flight must not move a deadline the user is already waiting on.
      final tuning = _tuning;
      _pollTimer = Timer.periodic(
        tuning.pollInterval,
        (_) => _poll(campaignId, budget: tuning.pollBudget),
      );
    } catch (e) {
      // A refusal ("Only open, visible listings can be promoted."), a Daraja
      // failure, or no connection at all — each in Help24's words. The offline
      // case used to fall to "Something went wrong", which named no cause.
      debugPrint('[PAYMENT][PROMO] start failed: $e');
      if (!mounted) return;
      setState(() {
        _phase = _PayPhase.failed;
        _payMessage = MpesaFailureCopy.forInitiation(e);
      });
    }
  }

  Future<void> _poll(String campaignId, {required int budget}) async {
    _polls++;
    try {
      final status = await PromotionService.paymentStatus(
        campaignId: campaignId,
        userId: widget.uid,
      );
      if (!mounted) return;
      final paymentStatus = status['payment_status']?.toString();
      final campaignStatus = status['campaign_status']?.toString();

      if (paymentStatus == 'paid') {
        _pollTimer?.cancel();
        setState(() {
          _phase = _PayPhase.success;
          _campaignStatus = campaignStatus;
          _payMessage = campaignStatus == 'active'
              ? 'Payment received. Your promotion is live!'
              : 'Payment received. Your promotion is being reviewed and '
                  'usually goes live within a few hours.';
        });
        return;
      }
      if (paymentStatus == 'failed') {
        _pollTimer?.cancel();
        final reason = status['failure_reason']?.toString();
        debugPrint('[PAYMENT][PROMO] payment failed: $reason');
        setState(() {
          _phase = _PayPhase.failed;
          // failure_reason is Daraja's ResultDesc or a server fault ("[Daraja]
          // STK push failed — HTTP 500: {…}") — read, never shown.
          _payMessage = MpesaFailureCopy.forResult(reason);
        });
        return;
      }
    } catch (_) {
      // transient poll error — keep trying until the window closes
    }
    if (_polls >= budget && mounted) {
      _pollTimer?.cancel();
      setState(() {
        _phase = _PayPhase.failed;
        _payMessage =
            'We did not receive a confirmation in time. If you entered your '
            'PIN, check Campaigns in a few minutes before paying again.';
      });
    }
  }

  // ── UI ──────────────────────────────────────────────────────────────────────

  bool get _payBusy => _phase == _PayPhase.sending || _phase == _PayPhase.awaitingPin;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_payBusy,
      child: Scaffold(
        appBar: AppBar(
          title: Text(switch (_step) {
            0 => 'Choose a listing',
            1 => 'Choose a package',
            _ => 'Review & pay',
          }),
        ),
        body: switch (_step) {
          0 => _buildListingStep(),
          1 => _buildPackageStep(),
          _ => _buildReviewStep(),
        },
      ),
    );
  }

  Widget _buildListingStep() {
    if (_offersError != null) {
      return _RetryView(message: _offersError!, onRetry: _loadOffers);
    }
    final offers = _offers;
    if (offers == null) return const Center(child: CircularProgressIndicator());
    if (offers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(AppIcons.listing, size: 44, color: AppTheme.primaryAccent),
              const SizedBox(height: 14),
              Text('No service listings yet',
                  style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              const Text(
                'Promotion features one of your service offers. Create an '
                'offer post first, then come back to promote it.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: offers.length,
      itemBuilder: (context, i) {
        final post = offers[i];
        final selected = _selectedPost?.id == post.id;
        return Card(
          margin: const EdgeInsets.only(bottom: 10),
          shape: RoundedRectangleBorder(
            borderRadius: AppRadius.mdAll,
            side: BorderSide(
              color: selected ? AppTheme.primaryAccent : Colors.transparent,
              width: 1.5,
            ),
          ),
          child: ListTile(
            title: Text(post.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text('${post.category.name} · ${post.location}'),
            trailing: selected
                ? const Icon(AppIcons.successFilled, color: AppTheme.primaryAccent)
                : const Icon(AppIcons.unselected),
            onTap: () => setState(() {
              _selectedPost = post;
              _step = 1;
            }),
          ),
        );
      },
    );
  }

  Widget _buildPackageStep() {
    if (_packagesError != null) {
      return _RetryView(message: _packagesError!, onRetry: _loadPackages);
    }
    final packages = _packages;
    if (packages == null) return const Center(child: CircularProgressIndicator());
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (final pkg in packages)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            shape: RoundedRectangleBorder(
              borderRadius: AppRadius.mdAll,
              side: BorderSide(
                color: _selectedPackage?.id == pkg.id
                    ? AppTheme.primaryAccent
                    : Colors.transparent,
                width: 1.5,
              ),
            ),
            child: ListTile(
              enabled: pkg.isPurchasable,
              title: Text(pkg.name, style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(pkg.description),
              ),
              trailing: pkg.isPurchasable
                  ? Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text('KES ${pkg.priceKes}',
                            style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                color: AppTheme.successGreen)),
                        Text('${pkg.durationDays} days',
                            style: Theme.of(context).textTheme.bodySmall),
                      ],
                    )
                  : Text('Contact us', style: Theme.of(context).textTheme.bodySmall),
              onTap: pkg.isPurchasable
                  ? () => setState(() {
                        _selectedPackage = pkg;
                        _step = 2;
                      })
                  : null,
            ),
          ),
      ],
    );
  }

  Widget _buildReviewStep() {
    final post = _selectedPost;
    final pkg = _selectedPackage;
    if (post == null || pkg == null) {
      return const Center(child: Text('Pick a listing and a package first.'));
    }

    if (_phase == _PayPhase.success) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(AppIcons.successFilled, size: 56, color: AppTheme.successGreen),
              const SizedBox(height: 16),
              Text(
                _campaignStatus == 'active' ? 'Your promotion is live!' : 'Payment received',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              Text(_payMessage, textAlign: TextAlign.center),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Done'),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Summary', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 12),
                _SummaryRow(label: 'Listing', value: post.title),
                _SummaryRow(label: 'Package', value: pkg.name),
                _SummaryRow(label: 'Duration', value: '${pkg.durationDays} days'),
                _SummaryRow(
                  label: 'Visibility',
                  value: 'Discover · Search · Categories · Nearby',
                ),
                // Whitespace, not a rule, sets the total apart.
                const SizedBox(height: AppSpace.lg),
                _SummaryRow(
                  label: 'Total',
                  value: 'KES ${pkg.priceKes}',
                  emphasize: true,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (_phase == _PayPhase.awaitingPin || _phase == _PayPhase.sending)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      _phase == _PayPhase.awaitingPin
                          ? 'Check your phone and enter your M-Pesa PIN.\n$_payMessage'
                          : _payMessage,
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (_phase == _PayPhase.failed)
          Card(
            color: AppTheme.errorRed.withValues(alpha: 0.08),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  const Icon(AppIcons.error, color: AppTheme.errorRed),
                  const SizedBox(width: 12),
                  Expanded(child: Text(_payMessage)),
                ],
              ),
            ),
          ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _payBusy ? null : _payNow,
          icon: const Icon(AppIcons.payment, size: 18),
          label: Text(_phase == _PayPhase.failed ? 'Try again' : 'Pay with M-Pesa'),
          style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
        ),
        const SizedBox(height: 8),
        Center(
          child: Text(
            'Paid to Help24 · Campaign starts automatically after approval',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }
}

class _SummaryRow extends StatelessWidget {
  final String label;
  final String value;
  final bool emphasize;
  const _SummaryRow({required this.label, required this.value, this.emphasize = false});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 90,
            child: Text(label, style: Theme.of(context).textTheme.bodySmall),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontWeight: emphasize ? FontWeight.w800 : FontWeight.w600,
                color: emphasize ? AppTheme.successGreen : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RetryView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  const _RetryView({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(message, textAlign: TextAlign.center, maxLines: 3, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: onRetry,
              icon: const Icon(AppIcons.refresh),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}
