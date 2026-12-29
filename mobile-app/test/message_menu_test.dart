import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/models/chat_presentation.dart';
import 'package:help24/models/post_model.dart';
import 'package:help24/theme/app_theme.dart';
import 'package:help24/widgets/chat/chat_bubbles.dart';
import 'package:help24/widgets/chat_ui.dart';

import 'support/chat_fixtures.dart';

/// The message you hold stays exactly where it is, and its menu always fits.
void main() {
  const alone = RunPosition(first: true, last: true);

  /// A thread of [count] messages under a 60 px header.
  Future<List<String>> thread(
    WidgetTester tester, {
    int count = 30,
    EdgeInsets insets = EdgeInsets.zero,
    double textScale = 1,
    String Function(int i)? text,
    bool Function(int i)? mine,
  }) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final did = <String>[];
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          viewInsets: insets,
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Material(
        child: Column(children: [
          const SizedBox(height: 60),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: count,
              itemBuilder: (context, i) {
                final Message m = ChatFixtures.text(text?.call(i) ?? 'Message $i',
                    mine: mine?.call(i) ?? true, t: ChatFixtures.at(9, 0));
                return ChatMessageRow(
                  mine: m.isMe,
                  position: alone,
                  onLongPress: (bubble) => showMessageContextMenu(
                    context,
                    message: m,
                    bubble: bubble,
                    onReply: () => did.add('reply'),
                    onCopy: () => did.add('copy'),
                    onInfo: () => did.add('info'),
                    onDeleteForMe: () => did.add('delete'),
                    onReport: m.isMe ? null : () => did.add('report'),
                  ),
                  bubble: KeyedSubtree(
                    key: ValueKey('bubble $i'),
                    child: ChatTextBubble(message: m, position: alone, time: '9:00 AM'),
                  ),
                );
              },
            ),
          ),
        ]),
      ),
    ));
    await tester.pumpAndSettle();
    return did;
  }

  Finder bubble(int i) => find.byKey(ValueKey('bubble $i'));

  /// The action card, rows and padding included.
  Rect menu(WidgetTester tester) => tester.getRect(
      find.ancestor(of: find.text('Reply'), matching: find.byType(Container)).last);

  /// The strip of screen where the message is lit.
  Rect lit(WidgetTester tester) => tester.getRect(
      find.ancestor(of: find.byType(RawImage), matching: find.byType(ClipRect)).first);

  testWidgets('the message is lit exactly where it was, from the first frame',
      (tester) async {
    await thread(tester);
    final before = tester.getRect(bubble(3));
    await tester.longPress(bubble(3));
    await tester.pump();
    expect(find.byType(RawImage), findsOneWidget);
    expect(lit(tester), before);
    // Solid throughout: only the dim and the menu fade.
    expect(
      find.ancestor(
          of: find.byType(RawImage), matching: find.byType(FadeTransition)),
      findsNothing,
    );
    await tester.pumpAndSettle();
    expect(lit(tester), before);
    expect(tester.getRect(bubble(3)), before);
    expect(tester.takeException(), isNull);
  });

  testWidgets('it opens under the message, on the message\'s side',
      (tester) async {
    await thread(tester, mine: (i) => i != 4);
    await tester.longPress(bubble(3));
    await tester.pumpAndSettle();
    expect(menu(tester).top, closeTo(tester.getRect(bubble(3)).bottom + 8, 1));
    expect(menu(tester).right, closeTo(tester.getRect(bubble(3)).right, 1));
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsNothing);

    await tester.longPress(bubble(4));
    await tester.pumpAndSettle();
    expect(menu(tester).left, closeTo(tester.getRect(bubble(4)).left, 1));
    expect(find.text('Report'), findsOneWidget);
  });

  testWidgets('near the bottom it opens above instead', (tester) async {
    await thread(tester);
    final last = tester
        .widgetList<KeyedSubtree>(find.byWidgetPredicate((w) =>
            w is KeyedSubtree && '${w.key}'.contains('bubble')))
        .map((w) => find.byWidget(w))
        .where((f) => tester.getRect(f).bottom <= 790)
        .last;
    final at = tester.getRect(last);
    await tester.longPress(last);
    await tester.pumpAndSettle();
    expect(menu(tester).bottom, closeTo(at.top - 8, 0.01));
    expect(lit(tester), at);
  });

  testWidgets('it stays above an open keyboard', (tester) async {
    await thread(tester, insets: const EdgeInsets.only(bottom: 300));
    final at = tester.getRect(bubble(9));
    await tester.longPress(bubble(9));
    await tester.pumpAndSettle();
    expect(menu(tester).bottom, lessThanOrEqualTo(500));
    expect(menu(tester).bottom, closeTo(at.top - 8, 1));
  });

  testWidgets('a message taller than the screen still gets a whole menu',
      (tester) async {
    await thread(tester, count: 3, text: (_) => 'A long message. ' * 300);
    await tester.longPressAt(const Offset(250, 400));
    await tester.pumpAndSettle();
    expect(menu(tester).top, greaterThanOrEqualTo(12));
    expect(menu(tester).bottom, lessThanOrEqualTo(800 - 12));
    // Lit only inside the thread, never over the header.
    expect(lit(tester).top, greaterThanOrEqualTo(60));
    expect(lit(tester).bottom, lessThanOrEqualTo(800));
  });

  testWidgets('it fits at the largest text size', (tester) async {
    await thread(tester, textScale: 2);
    await tester.longPress(bubble(2));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final m = menu(tester);
    expect(m.top >= 12 && m.bottom <= 788, isTrue, reason: '$m');
    expect(m.contains(tester.getCenter(find.text('Delete for me'))), isTrue);
  });

  testWidgets('an action runs once and closes it; back only closes it',
      (tester) async {
    final did = await thread(tester);
    await tester.longPress(bubble(3));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(did, ['copy']);
    expect(find.byType(RawImage), findsNothing);

    await tester.longPress(bubble(3));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsNothing);
    expect(did, ['copy']);
  });

  testWidgets('it leaves an open keyboard alone', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    late BuildContext held;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: Material(
        child: Column(children: [
          TextField(focusNode: focus),
          RepaintBoundary(
            child: Builder(builder: (context) {
              held = context;
              return const Text('Hold me');
            }),
          ),
        ]),
      ),
    ));
    focus.requestFocus();
    await tester.pumpAndSettle();
    showMessageContextMenu(held,
        message: ChatFixtures.text('Hold me', mine: true, t: ChatFixtures.at(9, 0)),
        bubble: held,
        onReply: () {});
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsOneWidget);
    expect(focus.hasFocus, isTrue);
  });
}
