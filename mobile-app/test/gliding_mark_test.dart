import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/theme/app_theme.dart';
import 'package:help24/theme/tokens.dart';
import 'package:help24/widgets/filter_pill.dart';
import 'package:help24/widgets/gliding_mark.dart';

/// The amber mark is one object that travels. These pin what makes it read
/// that way: it rests exactly on the chosen pill, it stretches from the old
/// choice towards the new one, and a second tap picks it up where it is.
void main() {
  const labels = ['All', 'Requests', 'Offers', 'Jobs'];
  final amber = AppColors.light.accentFill;

  Future<void> pump(WidgetTester tester, {double textScale = 1}) async {
    var selected = 0;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: Scaffold(
          body: Center(
            child: StatefulBuilder(
              builder: (_, setState) => FilterPills(
                labels: labels,
                selected: selected,
                onSelected: (i) => setState(() => selected = i),
              ),
            ),
          ),
        ),
      ),
    ));
  }

  /// The amber shape on this frame, in the row's own coordinates.
  Rect mark(WidgetTester tester) {
    final found = <Rect>[];
    final row = tester.renderObject(find
        .descendant(
            of: find.byType(GlidingMark), matching: find.byType(CustomPaint))
        .first);
    expect(row, paints..everything((method, args) {
      if (method == #drawRRect &&
          (args[1] as Paint).color.toARGB32() == amber.toARGB32()) {
        found.add((args[0] as RRect).outerRect);
      }
      return true;
    }));
    return found.single;
  }

  Rect pill(WidgetTester tester, String label) {
    final row = tester.getTopLeft(find.byType(GlidingMark));
    return tester
        .getRect(find
            .ancestor(of: find.text(label), matching: find.byType(Container))
            .first)
        .shift(-row);
  }

  testWidgets('it is in place on the first frame, exactly on the pill',
      (tester) async {
    await pump(tester);
    expect(mark(tester), pill(tester, 'All'));
    expect(pill(tester, 'All').height, 40);
  });

  testWidgets('it travels: stretched on the way, exact on arrival',
      (tester) async {
    await pump(tester);
    final from = mark(tester);
    await tester.tap(find.text('Offers'));
    await tester.pump();
    expect(mark(tester).left, closeTo(from.left, 0.01),
        reason: 'it leaves from where it was');

    await tester.pump(const Duration(milliseconds: 70));
    final mid = mark(tester);
    expect(mid.left, greaterThan(from.left));
    expect(mid.right, lessThanOrEqualTo(pill(tester, 'Offers').right + 0.01));
    expect(mid.width, greaterThan(pill(tester, 'Offers').width),
        reason: 'the leading edge is ahead of the trailing one');

    await tester.pumpAndSettle();
    expect(mark(tester), pill(tester, 'Offers'));
  });

  testWidgets('a second tap continues from where the mark is', (tester) async {
    await pump(tester);
    await tester.tap(find.text('Jobs'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    final mid = mark(tester);
    await tester.tap(find.text('All'));
    await tester.pump();
    expect(mark(tester).left, closeTo(mid.left, 0.01));
    expect(mark(tester).right, closeTo(mid.right, 0.01));
    await tester.pumpAndSettle();
    expect(mark(tester), pill(tester, 'All'));
  });

  testWidgets('it follows the pills at a larger text size', (tester) async {
    await pump(tester, textScale: 1.5);
    await tester.tap(find.text('Requests'));
    await tester.pumpAndSettle();
    expect(mark(tester), pill(tester, 'Requests'));
  });

  testWidgets('with animations removed it is there at once', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await pump(tester);
    await tester.tap(find.text('Offers'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(mark(tester), pill(tester, 'Offers'));
  });

  testWidgets('the chosen pill is announced as selected', (tester) async {
    final handle = tester.ensureSemantics();
    await pump(tester);
    await tester.tap(find.text('Jobs'));
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(find.text('Jobs')),
      isSemantics(isSelected: true, isButton: true),
    );
    handle.dispose();
  });
}
