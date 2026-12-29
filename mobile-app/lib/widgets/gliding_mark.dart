import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../theme/tokens.dart';

/// THE MARK THAT SAYS WHICH ONE IS CHOSEN, travelling from the old choice to
/// the new one.
///
/// Used by the bottom bar (the short amber rule) and by [FilterPills] (the
/// amber fill). One widget for both, so "selected" moves the same way
/// everywhere in the app.
///
/// ── Why it travels ──────────────────────────────────────────────────────
/// The mark used to fade out in one place and fade in at another, which says
/// where you are but not where you came from. Its leading edge now sets off
/// first and its trailing edge catches up, so one object is seen moving.
///
/// ── Why it is painted, not laid out ─────────────────────────────────────
/// The options have different widths, and those widths change with the text
/// size and with the selected label's weight. [paint] runs after layout, so it
/// reads where each slot really is on that very frame. There is nothing to
/// measure beforehand, nothing to keep in sync, and no first frame without a
/// mark.
class GlidingMark extends StatefulWidget {
  const GlidingMark({
    super.key,
    required this.index,
    required this.slots,
    required this.color,
    required this.child,
    this.rest,
  });

  /// Which of [slots] is chosen.
  final int index;

  /// One key per option, on the box the mark should fill. They live inside
  /// [child].
  final List<GlobalKey> slots;

  final Color color;

  /// How an option looks when the mark is elsewhere, or null for nothing.
  final ({Color fill, Color outline})? rest;

  /// The options themselves. Drawn on top of the mark.
  final Widget child;

  @override
  State<GlidingMark> createState() => _GlidingMarkState();
}

class _GlidingMarkState extends State<GlidingMark>
    with SingleTickerProviderStateMixin {
  // Starts finished: the first frame shows the mark in place, not arriving.
  late final AnimationController _run = AnimationController(
    vsync: this,
    duration: AppMotion.glide,
    value: 1,
  );

  /// Where the mark was last drawn. A second tap mid-flight continues from
  /// there instead of jumping back to a slot.
  Rect? _drawn;
  Rect? _from;

  @override
  void didUpdateWidget(GlidingMark old) {
    super.didUpdateWidget(old);
    if (old.index == widget.index) return;
    _from = _drawn;
    _run.forward(from: 0);
  }

  @override
  void dispose() {
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
        painter: _GlidingMarkPainter(
          state: this,
          index: widget.index,
          color: widget.color,
          rest: widget.rest,
        ),
        child: widget.child,
      );
}

class _GlidingMarkPainter extends CustomPainter {
  _GlidingMarkPainter({
    required this.state,
    required this.index,
    required this.color,
    required this.rest,
  }) : super(repaint: state._run);

  final _GlidingMarkState state;
  final int index;
  final Color color;
  final ({Color fill, Color outline})? rest;

  static const Curve _leading = Interval(0, 0.6, curve: Curves.easeOutCubic);
  static const Curve _trailing = Interval(0.08, 1, curve: Curves.easeOutCubic);

  Rect? _slot(int i) {
    if (i < 0 || i >= state.widget.slots.length) return null;
    final box = state.widget.slots[i].currentContext?.findRenderObject();
    final canvasBox = state.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || canvasBox == null) return null;
    return box.localToGlobal(Offset.zero, ancestor: canvasBox) & box.size;
  }

  /// Both ends of every shape are fully round, whatever its height.
  RRect _capsule(Rect r) =>
      RRect.fromRectAndRadius(r, Radius.circular(r.height / 2));

  @override
  void paint(Canvas canvas, Size size) {
    final t = state._run.value;
    final target = _slot(index);

    final rest = this.rest;
    if (rest != null) {
      final fill = Paint()..color = rest.fill;
      final outline = Paint()
        ..color = rest.outline
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1;
      for (var i = 0; i < state.widget.slots.length; i++) {
        // Under a mark that has arrived there is nothing to draw, and drawing
        // it would leave a faint outline around the amber.
        if (i == index && t == 1) continue;
        final r = _slot(i);
        if (r == null) continue;
        canvas.drawRRect(_capsule(r), fill);
        canvas.drawRRect(_capsule(r.deflate(0.5)), outline);
      }
    }

    if (target == null) return;
    final from = state._from;
    var mark = target;
    if (from != null && t < 1) {
      final forward = target.left >= from.left;
      final left = (forward ? _trailing : _leading).transform(t);
      final right = (forward ? _leading : _trailing).transform(t);
      mark = Rect.fromLTRB(
        lerpDouble(from.left, target.left, left)!,
        target.top,
        lerpDouble(from.right, target.right, right)!,
        target.bottom,
      );
    }
    state._drawn = mark;
    canvas.drawRRect(_capsule(mark), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_GlidingMarkPainter old) =>
      old.index != index || old.color != color || old.rest != rest;
}
