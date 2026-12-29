import 'package:flutter/material.dart';

import '../theme/tokens.dart';
import 'gliding_mark.dart';

/// A row of filter chips where exactly one is chosen: Discover's All /
/// Requests / Offers / Jobs and Activity's My posts / Applied / Saved /
/// Providers.
///
/// ONE definition, deliberately. Both rows previously carried their own inline
/// copy of the same decoration, so restyling one silently left the other on the
/// old look. Anything that reads as "a filter chip" in this app should come
/// from here.
///
/// Each pill keeps its own surface, its own boundary and real space between it
/// and its neighbours. It is not a segment of a shared track. What they share
/// is the amber fill, which glides from the old choice to the new one
/// ([GlidingMark]).
///
/// ── Selection is the brand moment ───────────────────────────────────────
/// The selected pill is the one place on Discover where the accent is spent,
/// and it is spent properly: brand gold `#E8A33D` with ink on top, 8.43:1.
/// It used to be an accent fill under WHITE text, which measured 4.53:1 with
/// indigo and would have measured 2.16:1 the moment the accent became gold —
/// the label colour was the thing that had to change, not the accent.
class FilterPills extends StatefulWidget {
  const FilterPills({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelected,
  });

  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelected;

  static const double _height = 40;
  static const EdgeInsets _padding = EdgeInsets.symmetric(horizontal: 16);

  @override
  State<FilterPills> createState() => _FilterPillsState();
}

class _FilterPillsState extends State<FilterPills> {
  late List<GlobalKey> _slots = _newSlots();

  List<GlobalKey> _newSlots() =>
      [for (final _ in widget.labels) GlobalKey()];

  @override
  void didUpdateWidget(FilterPills old) {
    super.didUpdateWidget(old);
    if (old.labels.length != widget.labels.length) _slots = _newSlots();
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.gutter),
      child: GlidingMark(
        index: widget.selected,
        slots: _slots,
        color: c.accentFill,
        rest: (fill: c.surfaceSunken, outline: c.borderHairline),
        child: Row(
          children: [
            for (var i = 0; i < widget.labels.length; i++) ...[
              if (i > 0) const SizedBox(width: AppSpace.sm),
              _pill(c, i),
            ],
          ],
        ),
      ),
    );
  }

  Widget _pill(AppColors c, int i) {
    final label = widget.labels[i];
    final isActive = i == widget.selected;
    return Semantics(
      button: true,
      selected: isActive,
      label: label,
      child: GestureDetector(
        onTap: () => widget.onSelected(i),
        behavior: HitTestBehavior.opaque,
        // The pill's shape is painted by GlidingMark, into this box.
        child: Container(
          key: _slots[i],
          height: FilterPills._height,
          padding: FilterPills._padding,
          alignment: Alignment.center,
          child: AnimatedDefaultTextStyle(
            duration: AppMotion.state,
            curve: AppMotion.enter,
            // Built from the role, not from a bare TextStyle:
            // AnimatedDefaultTextStyle REPLACES the inherited style rather than
            // merging it, so a from-scratch TextStyle silently dropped the app
            // font and fell back to the platform one — which is what made these
            // labels look softer than the rest of the screen.
            style: AppTypeScale.label.copyWith(
              fontFamily: AppTypeScale.family,
              fontSize: 14,
              color: isActive ? c.contentOnAccent : c.contentSecondary,
              fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
            ),
            child: Text(label),
          ),
        ),
      ),
    );
  }
}
