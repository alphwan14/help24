import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/payment_copy.dart';
import 'fade_swap.dart';

enum ReleasePhase { idle, asking, releasing, released }

/// THE STEP BEFORE MONEY LEAVES.
///
/// One tap used to release the whole payment. The button now opens, where it
/// is, into the question it was really asking: how much, to whom, and a way
/// back. Nothing pops up over the job being approved and nothing on the page
/// moves, so the person reads the answer next to the work it pays for.
///
/// It owns no money and calls no server. The screen says which [phase] is true
/// and this draws it.
class ReleaseStep extends StatefulWidget {
  const ReleaseStep({
    super.key,
    required this.phase,
    required this.amount,
    required this.provider,
    required this.onAsk,
    required this.onNotYet,
    required this.onRelease,
    this.partSent = false,
    this.already = false,
  });

  final ReleasePhase phase;

  /// Exactly what approving sends (JobLifecycle.leftToRelease).
  final double amount;

  /// The provider's name, or null when this phone has never learned it.
  final String? provider;

  /// Materials money already went out, so [amount] is the rest.
  final bool partSent;

  /// Approved before this was opened. Says so, and claims nothing about where
  /// the money is now.
  final bool already;

  final VoidCallback onAsk;
  final VoidCallback onNotYet;
  final VoidCallback onRelease;

  /// The confirming button lands under the finger that opened it. A double tap
  /// is not an answer to a question nobody has read yet.
  static const Duration readFirst = Duration(milliseconds: 500);

  @override
  State<ReleaseStep> createState() => _ReleaseStepState();
}

class _ReleaseStepState extends State<ReleaseStep> {
  bool _canConfirm = false;
  Timer? _reading;

  @override
  void didUpdateWidget(ReleaseStep old) {
    super.didUpdateWidget(old);
    if (old.phase == widget.phase) return;
    _reading?.cancel();
    _canConfirm = false;
    if (widget.phase == ReleasePhase.asking) {
      _reading = Timer(ReleaseStep.readFirst, () => _canConfirm = true);
    }
  }

  @override
  void dispose() {
    _reading?.cancel();
    super.dispose();
  }

  void _press() {
    switch (widget.phase) {
      case ReleasePhase.idle:
        HapticFeedback.selectionClick();
        widget.onAsk();
      case ReleasePhase.asking:
        if (!_canConfirm) return;
        HapticFeedback.mediumImpact();
        widget.onRelease();
      case ReleasePhase.releasing:
      case ReleasePhase.released:
        break;
    }
  }

  static const double _gap = AppSpace.sm;

  @override
  Widget build(BuildContext context) {
    final phase = widget.phase;
    final height =
        math.max(54.0, MediaQuery.textScalerOf(context).scale(15) * 1.4 + 26);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _words(context),
        const SizedBox(height: AppSpace.md),
        SizedBox(
          height: height,
          child: TweenAnimationBuilder<double>(
            tween: Tween(end: phase == ReleasePhase.asking ? 1 : 0),
            duration: AppMotion.glide,
            curve: Curves.easeOutCubic,
            builder: (context, open, _) => LayoutBuilder(
              builder: (context, box) {
                final way = box.maxWidth * 0.34;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (open > 0)
                      ClipRect(
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          widthFactor: open.clamp(0, 1),
                          child: Opacity(
                            opacity: open.clamp(0, 1),
                            child: Padding(
                              padding:
                                  const EdgeInsetsDirectional.only(end: _gap),
                              child: SizedBox(width: way, child: _notYet()),
                            ),
                          ),
                        ),
                      ),
                    Expanded(child: _main(context)),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  /// The question, and later the outcome. Both are always laid out, so the
  /// button under them is in the same place at every step.
  Widget _words(BuildContext context) {
    final c = AppColors.of(context);
    final phase = widget.phase;
    final lead = AppTypeScale.label.copyWith(
        fontFamily: AppTypeScale.family, fontSize: 15, color: c.contentPrimary);
    final asks =
        phase == ReleasePhase.asking || phase == ReleasePhase.releasing;
    Widget line(bool shown, Widget child) => AnimatedOpacity(
          opacity: shown ? 1 : 0,
          // The one leaving is gone before the other is readable.
          duration: shown ? AppMotion.transition : AppMotion.state,
          curve: shown ? const Interval(0.4, 1) : Curves.easeOut,
          child: child,
        );
    return Semantics(
      liveRegion: true,
      container: true,
      child: Stack(
        alignment: AlignmentDirectional.bottomStart,
        children: [
          line(
            asks,
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ReleaseCopy.question(
                    amount: widget.amount,
                    provider: widget.provider,
                    partSent: widget.partSent,
                  ),
                  style: lead,
                ),
                const SizedBox(height: 2),
                Text(
                  ReleaseCopy.noUndo,
                  style: AppTypeScale.meta.copyWith(
                    fontFamily: AppTypeScale.family,
                    fontSize: 13,
                    color: c.contentSecondary,
                  ),
                ),
              ],
            ),
          ),
          line(
            phase == ReleasePhase.released && !widget.already,
            Text(
              ReleaseCopy.onItsWay(
                  amount: widget.amount, provider: widget.provider),
              style: lead,
            ),
          ),
        ],
      ),
    );
  }

  Widget _notYet() => OutlinedButton(
        onPressed: widget.phase == ReleasePhase.asking ? widget.onNotYet : null,
        style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
        child: const FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(ReleaseCopy.notYet, maxLines: 1),
        ),
      );

  /// One button the whole way through. Only its words, and at the end its
  /// colour, change.
  Widget _main(BuildContext context) {
    final c = AppColors.of(context);
    final phase = widget.phase;
    final done = phase == ReleasePhase.released;
    final label = switch (phase) {
      ReleasePhase.idle => ReleaseCopy.approve,
      ReleasePhase.asking => ReleaseCopy.button(widget.amount),
      ReleasePhase.releasing => ReleaseCopy.releasing,
      ReleasePhase.released =>
        widget.already ? ReleaseCopy.approved : ReleaseCopy.released,
    };
    final ink = done ? c.positiveText : Colors.white;
    final pressable = phase == ReleasePhase.idle || phase == ReleasePhase.asking;
    return Semantics(
      button: !done,
      enabled: pressable,
      label: label,
      excludeSemantics: true,
      onTap: pressable ? _press : null,
      child: TweenAnimationBuilder<Color?>(
        tween: ColorTween(
            end: done ? c.positiveSubtle : AppTheme.successGreen),
        duration: AppMotion.glide,
        builder: (context, fill, child) => Material(
          color: fill,
          borderRadius: AppRadius.mdAll,
          clipBehavior: Clip.antiAlias,
          child: child,
        ),
        child: InkWell(
          // The default press colour is a pale grey, which made a green button
          // look switched off for half a second.
          splashColor: Colors.white.withValues(alpha: 0.14),
          highlightColor: Colors.transparent,
          onTap: pressable ? _press : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
            child: FadeSwap(
              subject: phase,
              child: Center(
                key: ValueKey(phase),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (phase == ReleasePhase.releasing) ...[
                        SizedBox(
                          width: 18,
                          height: 18,
                          // The theme's track is nearly white: behind a white
                          // ring it hides that anything is turning.
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: ink,
                            backgroundColor: ink.withValues(alpha: 0.3),
                          ),
                        ),
                        const SizedBox(width: AppSpace.sm),
                      ],
                      if (done) ...[
                        Icon(AppIcons.check, size: 20, color: ink),
                        const SizedBox(width: AppSpace.sm),
                      ],
                      Text(
                        label,
                        maxLines: 1,
                        style: AppTypeScale.label.copyWith(
                          fontFamily: AppTypeScale.family,
                          fontSize: 15,
                          color: ink,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
