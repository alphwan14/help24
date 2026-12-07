import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/hire_again_cache.dart';
import '../services/hire_again_service.dart';
import '../theme/tokens.dart';
import '../utils/action_feedback.dart';
import '../utils/error_mapper.dart';
import '../utils/format_utils.dart';

/// The bottom bar of a Hire again request while it waits for an answer.
///
/// The provider sees Accept and Decline. The customer sees that it is waiting
/// and can withdraw it. Once the provider accepts, the job screen's normal
/// bar takes over (Secure Service for the customer, Mark Job Done for the
/// provider), so this widget only ever covers the part before a yes.
class HireAgainBar extends StatefulWidget {
  final String postId;
  final String currentUserId;
  final bool viewerIsProvider;

  /// The asked price, prefilled when the provider accepts.
  final int price;

  /// The other person's first name, when known, for the copy.
  final String? otherName;

  /// Called with the new state after an answer, so the screen can redraw.
  final ValueChanged<HireAgainState> onAnswered;

  const HireAgainBar({
    super.key,
    required this.postId,
    required this.currentUserId,
    required this.viewerIsProvider,
    required this.price,
    required this.onAnswered,
    this.otherName,
  });

  @override
  State<HireAgainBar> createState() => _HireAgainBarState();
}

class _HireAgainBarState extends State<HireAgainBar> {
  bool _busy = false;

  Future<void> _run(Future<HireAgainState> Function() action, String done) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final state = await action();
      // A pending request just ended: what each finished job offers changes.
      HireAgainCache.instance.forgetAll();
      if (!mounted) return;
      ActionFeedback.success(context, done);
      widget.onAnswered(state);
    } on HireAgainException catch (e) {
      if (!mounted) return;
      final authored = e.userMessage;
      if (authored != null) {
        ActionFeedback.info(context, authored);
      } else {
        ActionFeedback.failure(context, e, context_: ErrorContext.generic);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _accept() async {
    final price = await showDialog<int>(
      context: context,
      builder: (_) => _AcceptDialog(askedPrice: widget.price),
    );
    if (price == null) return;
    await _run(() async {
      await HireAgainService.accept(
        postId: widget.postId,
        providerUserId: widget.currentUserId,
        price: price == widget.price ? null : price,
      );
      return HireAgainState.accepted;
    }, "Accepted. We'll tell you when the payment is secured.");
  }

  Future<void> _close() async {
    final provider = widget.viewerIsProvider;
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(provider ? 'Decline this job?' : 'Withdraw this request?'),
        content: Text(provider
            ? 'The customer will be told you can\'t take it. It does not count against you.'
            : 'The provider will be told you withdrew it.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep it')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(provider ? 'Decline' : 'Withdraw'),
          ),
        ],
      ),
    );
    if (sure != true) return;
    await _run(
      () => HireAgainService.close(postId: widget.postId, userId: widget.currentUserId),
      provider ? 'Declined.' : 'Request withdrawn.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    if (widget.viewerIsProvider) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${widget.otherName ?? 'A past customer'} wants to hire you again, '
            'for ${formatPriceDisplay(widget.price.toDouble())}.',
            style: TextStyle(color: c.contentSecondary, fontSize: 13.5, height: 1.4),
          ),
          const SizedBox(height: AppSpace.sm),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 52,
                  child: OutlinedButton(
                    onPressed: _busy ? null : _close,
                    child: const Text('Decline'),
                  ),
                ),
              ),
              const SizedBox(width: AppSpace.md),
              Expanded(
                flex: 2,
                child: SizedBox(
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _busy ? null : _accept,
                    child: _busy
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Accept'),
                  ),
                ),
              ),
            ],
          ),
        ],
      );
    }
    return Row(
      children: [
        Expanded(
          child: Text(
            'Waiting for ${widget.otherName ?? 'the provider'} to accept. '
            "You'll pay once they do.",
            style: TextStyle(color: c.contentSecondary, fontSize: 13.5, height: 1.4),
          ),
        ),
        const SizedBox(width: AppSpace.md),
        TextButton(
          onPressed: _busy ? null : _close,
          child: const Text('Withdraw'),
        ),
      ],
    );
  }
}

/// Accept at the asked price, or the provider's own.
class _AcceptDialog extends StatefulWidget {
  final int askedPrice;
  const _AcceptDialog({required this.askedPrice});

  @override
  State<_AcceptDialog> createState() => _AcceptDialogState();
}

class _AcceptDialogState extends State<_AcceptDialog> {
  late final TextEditingController _price =
      TextEditingController(text: '${widget.askedPrice}');

  @override
  void dispose() {
    _price.dispose();
    super.dispose();
  }

  int? get _value {
    final p = int.tryParse(_price.text.trim());
    return (p != null && p >= 100) ? p : null;
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return AlertDialog(
      title: const Text('Accept this job'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'The customer asked ${formatPriceDisplay(widget.askedPrice.toDouble())}. '
            'Change it if the work needs a different price.',
            style: TextStyle(color: c.contentSecondary, fontSize: 13.5, height: 1.45),
          ),
          const SizedBox(height: AppSpace.md),
          TextField(
            controller: _price,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(7)],
            decoration: const InputDecoration(prefixText: 'KES '),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          onPressed: _value == null ? null : () => Navigator.pop(context, _value),
          child: const Text('Accept'),
        ),
      ],
    );
  }
}
