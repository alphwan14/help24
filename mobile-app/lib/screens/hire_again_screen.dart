import 'package:flutter/material.dart';
import '../utils/one_at_a_time.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../providers/auth_provider.dart';
import '../models/post_model.dart';
import '../services/hire_again_cache.dart';
import '../services/hire_again_service.dart';
import '../services/interaction_tracker.dart';
import '../services/post_service.dart';
import '../theme/tokens.dart';
import '../utils/action_feedback.dart';
import '../utils/error_mapper.dart';
import '../utils/format_utils.dart';
import '../utils/payment_utils.dart';
import 'post_detail_screen.dart';

/// Opens Hire again and, once a request is sent (or one is already waiting),
/// the job it made. Completes only when the person comes back from both, so
/// the caller can refresh then: after a send AND anything done on the job
/// (withdraw, an answer). Every entry point uses this.
///
/// Found on the S20+ (2026-12-05): the form used to replace itself with the
/// job, which ended the caller's wait at the send, so My providers still said
/// "Request sent" after the request was withdrawn.
Future<void> openHireAgain(
  BuildContext context, {
  required String providerId,
  HireAgainOptions? options,
}) async {
  final navigator = Navigator.of(context);
  final post = await navigator.push<PostModel>(
    MaterialPageRoute(builder: (_) => HireAgainScreen(providerId: providerId, options: options)),
  );
  if (post == null) return;
  // A request is now waiting: finished jobs with them stop offering a second.
  HireAgainCache.instance.forgetAll();
  await navigator.push(MaterialPageRoute<void>(builder: (_) => PostDetailScreen(post: post)));
}

/// Hire again: the same provider, a new job, filled in from the last one.
///
/// The provider gets it straight away and accepts or declines; nobody else
/// sees it. Once they accept, it is paid and protected like any job, and the
/// protection fee is the lower repeat fee (3%, at most KES 500). The form
/// shows that number as the price is typed, from the same table the server
/// charges by; the payment screen then shows the server's own quote.
class HireAgainScreen extends StatefulWidget {
  final String providerId;

  /// When known (provider profile, saved list), skips a round trip.
  final HireAgainOptions? options;

  const HireAgainScreen({super.key, required this.providerId, this.options});

  @override
  State<HireAgainScreen> createState() => _HireAgainScreenState();
}

class _HireAgainScreenState extends State<HireAgainScreen> {
  HireAgainOptions? _options;
  bool _loadFailed = false;
  bool _sending = false;

  final _title = TextEditingController();
  final _details = TextEditingController();
  final _price = TextEditingController();
  String _urgency = 'soon';

  @override
  void initState() {
    super.initState();
    final given = widget.options;
    if (given != null) {
      _apply(given);
    } else {
      _load();
    }
    _price.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _title.dispose();
    _details.dispose();
    _price.dispose();
    super.dispose();
  }

  String get _uid => context.read<AuthProvider>().currentUserId ?? '';

  Future<void> _load() async {
    setState(() => _loadFailed = false);
    try {
      final options = await HireAgainService.options(userId: _uid, providerId: widget.providerId);
      if (!mounted) return;
      _apply(options);
    } catch (e) {
      debugPrint('[HireAgain] options failed: $e');
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  void _apply(HireAgainOptions options) {
    final last = options.lastJob;
    if (last != null) {
      _title.text = last.title;
      _details.text = last.description ?? '';
      _price.text = last.amount > 0 ? '${last.amount}' : '';
    }
    setState(() => _options = options);
  }

  int? get _priceValue {
    final p = int.tryParse(_price.text.trim());
    return (p != null && p >= 100) ? p : null;
  }

  String get _name => _options?.lastJob?.providerName ?? 'them';

  Future<void> _send() async {
    final last = _options?.lastJob;
    final price = _priceValue;
    if (last == null || _sending) return;
    if (_title.text.trim().length < 3) {
      ActionFeedback.info(context, 'Say what you need in a few words.');
      return;
    }
    if (price == null) {
      ActionFeedback.info(context, 'Enter a price of at least KES 100.');
      return;
    }
    setState(() => _sending = true);
    final navigator = Navigator.of(context);
    try {
      final postId = await HireAgainService.request(
        userId: _uid,
        fromPostId: last.postId,
        title: _title.text.trim(),
        description: _details.text.trim(),
        price: price,
        urgency: _urgency,
      );
      if (!mounted) return;
      ActionFeedback.success(context, "Sent to $_name. We'll tell you when they answer.");
      // Hand the new job back: openHireAgain opens it, where its state shows.
      final post = await PostService.getPostById(postId).catchError((Object _) => null);
      if (post != null) {
        InteractionTracker.instance.trackHire(post, providerUserId: widget.providerId);
      }
      navigator.pop(post);
    } on HireAgainException catch (e) {
      if (!mounted) return;
      setState(() => _sending = false);
      final authored = e.userMessage;
      if (authored != null) {
        ActionFeedback.info(context, authored);
      } else {
        ActionFeedback.failure(context, e, context_: ErrorContext.generic, onRetry: _send);
      }
    }
  }

  /// One at a time: two taps used to pop this form AND the screen under it.
  Future<void> _openPending(String postId) => OneAtATime.run('open-post:$postId', () async {
        final navigator = Navigator.of(context);
        final post = await PostService.getPostById(postId).catchError((Object _) => null);
        if (post == null || !mounted) return;
        navigator.pop(post);
      });

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final options = _options;
    return Scaffold(
      backgroundColor: c.page,
      appBar: AppBar(
        backgroundColor: c.page,
        elevation: 0,
        title: Text('Hire again', style: TextStyle(color: c.contentPrimary, fontSize: 16, fontWeight: FontWeight.w600)),
        centerTitle: true,
      ),
      body: SafeArea(
        child: options == null
            ? (_loadFailed ? _failed(c) : const Center(child: CircularProgressIndicator()))
            : !options.available || options.lastJob == null
                ? _unavailable(c)
                : options.pendingPostId != null
                    ? _pending(c, options.pendingPostId!)
                    : _form(c, options.lastJob!),
      ),
    );
  }

  Widget _failed(AppColors c) => _message(
        c,
        "We couldn't load your past jobs with this provider.",
        actionLabel: 'Try again',
        onAction: _load,
      );

  Widget _unavailable(AppColors c) => _message(
        c,
        'You can hire someone again once a job with them is finished and paid through Help24.',
      );

  Widget _pending(AppColors c, String postId) => _message(
        c,
        'You already sent $_name a request. They have not answered yet.',
        actionLabel: 'Open the request',
        onAction: () => _openPending(postId),
      );

  Widget _message(AppColors c, String text, {String? actionLabel, VoidCallback? onAction}) {
    return Padding(
      padding: const EdgeInsets.all(AppSpace.xl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(text,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.contentSecondary, fontSize: 15, height: 1.5)),
          if (actionLabel != null) ...[
            const SizedBox(height: AppSpace.lg),
            TextButton(onPressed: onAction, child: Text(actionLabel)),
          ],
        ],
      ),
    );
  }

  Widget _form(AppColors c, HireAgainLastJob last) {
    final price = _priceValue;
    final fee = price == null ? null : repeatJobFee(price.toDouble());
    final label = TextStyle(color: c.contentSecondary, fontSize: 13, fontWeight: FontWeight.w600);

    return ListView(
      padding: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.sm, AppSpace.gutter, AppSpace.xxl),
      children: [
        Text(
          last.providerName == null ? 'Same provider, new job' : 'Hire ${last.providerName} again',
          style: TextStyle(color: c.contentPrimary, fontSize: 22, fontWeight: FontWeight.w700, height: 1.25),
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          'Last time: ${last.title}, ${formatPriceDisplay(last.amount.toDouble())}.',
          style: TextStyle(color: c.contentTertiary, fontSize: 13.5, height: 1.4),
        ),
        const SizedBox(height: AppSpace.xl),

        Text('What do you need?', style: label),
        const SizedBox(height: AppSpace.sm),
        TextField(
          controller: _title,
          maxLength: 120,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(counterText: ''),
        ),
        const SizedBox(height: AppSpace.lg),

        Text('Details', style: label),
        const SizedBox(height: AppSpace.sm),
        TextField(
          controller: _details,
          maxLength: 2000,
          minLines: 2,
          maxLines: 5,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(counterText: '', hintText: 'Anything different this time'),
        ),
        const SizedBox(height: AppSpace.lg),

        Text('Price', style: label),
        const SizedBox(height: AppSpace.sm),
        TextField(
          controller: _price,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(7)],
          decoration: const InputDecoration(prefixText: 'KES '),
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          'Last time you paid ${formatPriceDisplay(last.amount.toDouble())}. They can accept it or suggest their own.',
          style: TextStyle(color: c.contentTertiary, fontSize: 12.5, height: 1.4),
        ),
        const SizedBox(height: AppSpace.lg),

        Text('When', style: label),
        const SizedBox(height: AppSpace.sm),
        Wrap(
          spacing: AppSpace.sm,
          children: [
            for (final (value, text) in const [('urgent', 'Urgent'), ('soon', 'Soon'), ('flexible', 'Flexible')])
              ChoiceChip(
                label: Text(text),
                selected: _urgency == value,
                onSelected: (_) => setState(() => _urgency = value),
              ),
          ],
        ),
        const SizedBox(height: AppSpace.xl),

        // The repeat-job fee, as a number, before anything is sent.
        if (price != null && fee != null) ...[
          Text(
            'Payment protection: ${formatPriceDisplay(fee)}',
            style: TextStyle(color: c.contentPrimary, fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: AppSpace.xs),
          Text(
            fee < calculatePlatformFee(price.toDouble())
                ? 'A repeat job has a lower fee: '
                    '${formatPriceDisplay(fee)} instead of '
                    '${formatPriceDisplay(calculatePlatformFee(price.toDouble()))}. '
                    'Total if they accept at this price: ${formatPriceDisplay(price + fee)}.'
                : 'Total if they accept at this price: ${formatPriceDisplay(price + fee)}.',
            style: TextStyle(color: c.contentSecondary, fontSize: 13, height: 1.45),
          ),
          const SizedBox(height: AppSpace.xs),
          Text(
            'You pay only after they accept. Help24 holds the money until you approve the work.',
            style: TextStyle(color: c.contentTertiary, fontSize: 12.5, height: 1.45),
          ),
          const SizedBox(height: AppSpace.xl),
        ],

        SizedBox(
          height: 52,
          child: ElevatedButton(
            onPressed: _sending ? null : _send,
            child: _sending
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : Text('Send to $_name'),
          ),
        ),
      ],
    );
  }
}
