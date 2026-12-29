import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/widgets/feed_switcher.dart';

/// Two lists on top of each other read as doubled text. These pin that a
/// different question never shows both, and that the same question still does,
/// because there the rows are the same rows and taking them away would blink.
void main() {
  Future<void> show(WidgetTester tester, String question, String list,
          {bool instant = false}) =>
      tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: FeedSwitcher(
          question: question,
          instant: instant,
          child: Text(list, key: ValueKey(list)),
        ),
      ));

  double opacity(WidgetTester tester, String list) {
    final text = find.text(list);
    if (text.evaluate().isEmpty) return 0;
    return tester
        .widget<FadeTransition>(find
            .ancestor(of: text, matching: find.byType(FadeTransition))
            .first)
        .opacity
        .value;
  }

  /// The least visible of the two, at its worst across the whole swap.
  Future<double> worstOverlap(WidgetTester tester, String a, String b) async {
    var worst = 0.0;
    for (var ms = 0; ms < 300; ms += 8) {
      final both = [opacity(tester, a), opacity(tester, b)]..sort();
      if (both.first > worst) worst = both.first;
      await tester.pump(const Duration(milliseconds: 8));
    }
    return worst;
  }

  testWidgets('another question: the old list leaves before the new arrives',
      (tester) async {
    await show(tester, 'all', 'A');
    await tester.pumpAndSettle();
    await show(tester, 'offers', 'B');
    expect(await worstOverlap(tester, 'A', 'B'), lessThan(0.05));
    expect(opacity(tester, 'B'), 1);
    expect(find.text('A'), findsNothing);
  });

  testWidgets('the same question: the page never goes blank', (tester) async {
    await show(tester, 'all', 'A');
    await tester.pumpAndSettle();
    await show(tester, 'all', 'A2');
    var dimmest = 1.0;
    for (var ms = 0; ms < 240; ms += 8) {
      final a = opacity(tester, 'A'), b = opacity(tester, 'A2');
      final seen = a > b ? a : b;
      if (seen < dimmest) dimmest = seen;
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(dimmest, greaterThan(0.45));
  });

  testWidgets('a refresh after a pill change is a refresh again',
      (tester) async {
    await show(tester, 'all', 'A');
    await tester.pumpAndSettle();
    await show(tester, 'offers', 'B');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await show(tester, 'offers', 'B2');
    expect(await worstOverlap(tester, 'B', 'B2'), greaterThan(0.4));
  });

  testWidgets('the full answer landing mid-swap does not make the fade jump',
      (tester) async {
    await show(tester, 'all', 'A');
    await tester.pumpAndSettle();
    await show(tester, 'offers', 'stand-in');
    await tester.pump(const Duration(milliseconds: 150));
    final before = opacity(tester, 'stand-in');
    await show(tester, 'offers', 'B');
    expect(opacity(tester, 'stand-in'), closeTo(before, 0.35));
    await tester.pumpAndSettle();
    expect(opacity(tester, 'B'), 1);
    expect(find.text('stand-in'), findsNothing);
  });

  testWidgets('instant means no fade at all', (tester) async {
    await show(tester, 'all', 'A', instant: true);
    await show(tester, 'offers', 'B', instant: true);
    await tester.pump();
    expect(find.text('A'), findsNothing);
    expect(opacity(tester, 'B'), 1);
  });

  testWidgets('a list that arrived behind the splash still fades when it leaves',
      (tester) async {
    // On the S20+ the first pill tapped after opening the app made the list
    // vanish in one frame and left the page blank until the next one came.
    await show(tester, 'all', 'loading', instant: true);
    await show(tester, 'all', 'A', instant: true);
    await tester.pumpAndSettle();
    await show(tester, 'all', 'A');
    await show(tester, 'offers', 'B');
    await tester.pump(const Duration(milliseconds: 32));
    expect(opacity(tester, 'A'), inExclusiveRange(0.4, 1));
    expect(await worstOverlap(tester, 'A', 'B'), lessThan(0.05));
    expect(opacity(tester, 'B'), 1);
  });

  testWidgets('tapping through the pills quickly settles on the last one',
      (tester) async {
    await show(tester, 'all', 'A');
    for (final list in ['B', 'C', 'D', 'A']) {
      await show(tester, list, list);
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pumpAndSettle();
    expect(find.byType(Text), findsOneWidget);
    expect(opacity(tester, 'A'), 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('it can be taken away mid-swap', (tester) async {
    await show(tester, 'all', 'A');
    await show(tester, 'offers', 'B');
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
