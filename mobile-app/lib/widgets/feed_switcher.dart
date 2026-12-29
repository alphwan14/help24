import 'package:flutter/material.dart';

/// Swaps one state of the feed for the next.
///
/// Deliberately fade-only: a size or scale transition would make the swap
/// itself the thing the user notices, which is the opposite of the point. The
/// stack layout keeps both children at full size for the duration, so nothing
/// collapses, expands or reflows.
///
/// ── Two fades, and when each is right ───────────────────────────────────
/// SAME QUESTION, new answer (pull to refresh, a rebuilt ranking): the two
/// overlap. Most rows are the same rows in the same places, so overlapping
/// keeps them still. Taking the old list away first would blink the whole page
/// to change one row.
///
/// A DIFFERENT QUESTION (another pill, a filter, a search): the old list
/// leaves first, then the new one arrives. The rows have nothing in common, and
/// overlapping them drew two titles on top of each other for a quarter of a
/// second, which read as doubled text on the phone.
class FeedSwitcher extends StatefulWidget {
  const FeedSwitcher({
    super.key,
    required this.question,
    required this.child,
    this.instant = false,
  });

  /// What the feed on screen is an answer to.
  final Object? question;

  /// Swap with no fade at all. Behind an opaque screen there is nothing to
  /// smooth.
  final bool instant;

  /// Keyed by its caller. A new key is a swap, the same key is an edit in
  /// place.
  final Widget child;

  static const Duration duration = Duration(milliseconds: 240);

  @override
  State<FeedSwitcher> createState() => _FeedSwitcherState();
}

class _FeedSwitcherState extends State<FeedSwitcher>
    with TickerProviderStateMixin {
  late _Page _current =
      _Page(widget.child, vsync: this, inTurn: false, arrived: true);

  /// Lists on their way out, oldest first.
  final List<_Page> _leaving = [];

  @override
  void didUpdateWidget(FeedSwitcher old) {
    super.didUpdateWidget(old);
    if (Widget.canUpdate(widget.child, _current.child)) {
      _current.child = widget.child;
      return;
    }
    final before = _current;
    if (widget.instant) {
      for (final page in [..._leaving, before]) {
        page.dispose();
      }
      _leaving.clear();
      _current = _Page(widget.child, vsync: this, inTurn: false, arrived: true);
      return;
    }
    // The full answer often lands moments after a stand-in for it. While that
    // first swap is still running it keeps its style: changing the style of a
    // fade already in progress is a visible jump.
    final inTurn = old.question != widget.question ||
        (before.run.isAnimating && before.inTurn);
    _leaving.add(before);
    before.leave(inTurn: inTurn).whenComplete(() {
      if (!mounted || !_leaving.remove(before)) return;
      setState(() {});
      before.dispose();
    });
    _current = _Page(widget.child, vsync: this, inTurn: inTurn, arrived: false)
      ..run.forward();
  }

  @override
  void dispose() {
    for (final page in [..._leaving, _current]) {
      page.dispose();
    }
    _leaving.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
        fit: StackFit.expand,
        children: [
          for (final page in [..._leaving, _current])
            FadeTransition(key: page.key, opacity: page, child: page.child),
        ],
      );
}

/// One list and how visible it is.
///
/// Not AnimatedSwitcher: that fixes how long a list takes to LEAVE at the
/// moment it arrives. Discover's first list arrives behind the splash, where a
/// swap takes no time, so on the first pill tapped after opening the app it
/// vanished in one frame and left the page blank until the new list faded in.
class _Page extends Animation<double>
    with AnimationWithParentMixin<double> {
  _Page(
    this.child, {
    required TickerProvider vsync,
    required this.inTurn,
    required bool arrived,
  }) : run = AnimationController(
          vsync: vsync,
          duration: FeedSwitcher.duration,
          value: arrived ? 1 : 0,
        );

  final Key key = UniqueKey();
  final AnimationController run;
  Widget child;

  /// Leaves before the next one arrives, rather than overlapping it.
  bool inTurn;

  /// Leaving after having fully arrived.
  bool _leavingFromRest = false;

  static const Curve _arrive = Interval(0.35, 1, curve: Curves.easeOut);

  /// Runs backwards, from 1 to 0: gone by the time the new one starts.
  static const Curve _leave = Interval(0.65, 1);

  /// One caught halfway in keeps its style and retraces its own curve, so it
  /// never jumps.
  TickerFuture leave({required bool inTurn}) {
    if (!run.isAnimating) {
      this.inTurn = inTurn;
      _leavingFromRest = true;
    }
    return run.reverse();
  }

  @override
  Animation<double> get parent => run;

  @override
  double get value {
    final curve = inTurn
        ? (_leavingFromRest ? _leave : _arrive)
        : (_leavingFromRest ? Curves.easeIn : Curves.easeOut);
    return curve.transform(run.value);
  }

  void dispose() => run.dispose();
}
