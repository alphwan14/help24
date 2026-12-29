import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/tokens.dart';
import 'fade_swap.dart';

enum PayPhase {
  /// A button.
  ready,

  /// A thin line with something moving on it.
  working,

  /// The money is held. A statement, not a button.
  held,
}

/// THE PAY BUTTON, WHICH CARRIES THE PAYMENT THROUGH.
///
/// One payment used to replace the whole page seven times, and the amount being
/// paid was on none of the pages in between. Now the page stays and this one
/// object changes: the button thins into a line while M-Pesa works, and the
/// line opens into what happened.
///
/// The line has no percentage and never fills up. M-Pesa does not say how far
/// along a payment is, so anything that looked like progress would be made up.
class PayCarrier extends StatefulWidget {
  const PayCarrier({
    super.key,
    required this.phase,
    required this.label,
    required this.onPay,
  });

  final PayPhase phase;

  /// The words on the button, or on what it became. Not shown while working.
  final String label;

  /// Null draws the button unavailable.
  final VoidCallback? onPay;

  static double heightOf(BuildContext context) =>
      math.max(54.0, MediaQuery.textScalerOf(context).scale(15) * 1.4 + 26);

  @override
  State<PayCarrier> createState() => _PayCarrierState();
}

class _PayCarrierState extends State<PayCarrier>
    with SingleTickerProviderStateMixin {
  static const double _line = 6;

  late final AnimationController _run;

  /// While the button thins, it keeps the words it had.
  late String _label = widget.label;

  @override
  void initState() {
    super.initState();
    // Made here, not on first use: a page closed without paying would
    // otherwise make it while being torn down.
    _run = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    );
    if (widget.phase == PayPhase.working) _run.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(PayCarrier old) {
    super.didUpdateWidget(old);
    if (widget.phase != PayPhase.working) _label = widget.label;
    if (old.phase == widget.phase) return;
    if (widget.phase == PayPhase.working) {
      _run
        ..value = 0
        ..repeat(reverse: true);
    } else {
      _run.stop();
    }
  }

  @override
  void dispose() {
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final phase = widget.phase;
    final working = phase == PayPhase.working;
    final held = phase == PayPhase.held;
    final press = phase == PayPhase.ready ? widget.onPay : null;
    final fill = switch (phase) {
      PayPhase.ready => press == null ? c.surfaceSunken : c.actionFill,
      PayPhase.working => c.borderHairline,
      PayPhase.held => c.positiveSubtle,
    };
    final ink = held
        ? c.positiveText
        : press == null && !working
            ? c.contentTertiary
            : c.contentOnAction;
    final full = PayCarrier.heightOf(context);
    final still = MediaQuery.disableAnimationsOf(context);

    return Semantics(
      button: phase == PayPhase.ready,
      enabled: phase == PayPhase.ready ? press != null : null,
      label: working ? null : widget.label,
      excludeSemantics: true,
      onTap: press,
      child: SizedBox(
        height: full,
        child: Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween(end: working ? 1 : 0),
            duration: AppMotion.sheet,
            curve: Curves.easeInOutCubic,
            builder: (context, thin, _) => TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: fill),
              duration: AppMotion.sheet,
              builder: (context, color, _) => SizedBox(
                width: double.infinity,
                height: lerpDouble(full, _line, thin),
                child: Material(
                  color: color,
                  borderRadius: AppRadius.mdAll,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    splashColor: c.contentOnAction.withValues(alpha: 0.14),
                    highlightColor: Colors.transparent,
                    onTap: press,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (thin > 0.6)
                          CustomPaint(
                            painter: _Moving(
                              run: _run,
                              still: still,
                              color: c.accentFill
                                  .withValues(alpha: (thin - 0.6) / 0.4),
                            ),
                          ),
                        // Gone before the line is thin, back once it is not.
                        if (thin < 0.5)
                          Opacity(
                            opacity: 1 - thin * 2,
                            child: OverflowBox(
                              maxHeight: full,
                              child: _words(ink, held),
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
      ),
    );
  }

  Widget _words(Color ink, bool held) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (held) ...[
                  Icon(AppIcons.check, size: 20, color: ink),
                  const SizedBox(width: AppSpace.sm),
                ],
                Text(
                  _label,
                  maxLines: 1,
                  style: AppTypeScale.label.copyWith(
                    fontFamily: AppTypeScale.family,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}

/// A short stretch of amber going back and forth.
class _Moving extends CustomPainter {
  _Moving({required this.run, required this.still, required this.color})
      : super(repaint: run);

  final Animation<double> run;

  /// The phone asks for no movement: it rests in the middle.
  final bool still;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final length = size.width * 0.3;
    final t = still ? 0.5 : Curves.easeInOut.transform(run.value);
    final at = Rect.fromLTWH((size.width - length) * t, 0, length, size.height);
    canvas.drawRRect(
      RRect.fromRectAndRadius(at, Radius.circular(size.height / 2)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_Moving old) => old.color != color || old.still != still;
}

/// What is happening, under [PayCarrier]. Its place is kept, so nothing moves
/// when one sentence takes the place of another.
class PayWords extends StatelessWidget {
  const PayWords({super.key, this.title, this.detail, this.problem = false});

  final String? title;
  final String? detail;

  /// [title] is why a payment did not go through.
  final bool problem;

  /// The room it keeps. Every sentence fits it at 360 wide; a longer one
  /// makes more.
  static double heightOf(BuildContext context) =>
      MediaQuery.textScalerOf(context).scale(80);

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final title = this.title, detail = this.detail;
    return Semantics(
      liveRegion: true,
      container: true,
      child: AnimatedSize(
        duration: AppMotion.transition,
        curve: AppMotion.enter,
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: heightOf(context),
          ),
          child: FadeSwap(
            subject: (title, detail),
            fit: StackFit.loose,
            child: SizedBox(
              key: ValueKey((title, detail)),
              width: double.infinity,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (title != null)
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: AppTypeScale.label.copyWith(
                        fontFamily: AppTypeScale.family,
                        fontSize: 15,
                        height: 1.35,
                        color: problem ? c.criticalText : c.contentPrimary,
                      ),
                    ),
                  if (detail != null) ...[
                    const SizedBox(height: AppSpace.xs),
                    Text(
                      detail,
                      textAlign: TextAlign.center,
                      style: AppTypeScale.meta.copyWith(
                        fontFamily: AppTypeScale.family,
                        fontSize: 13,
                        height: 1.4,
                        color: c.contentSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
