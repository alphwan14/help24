import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/models/moderation.dart';
import 'package:help24/providers/auth_provider.dart';
import 'package:help24/theme/app_theme.dart';
import 'package:help24/widgets/account_restriction.dart';
import 'package:help24/widgets/application_modal.dart';
import 'package:help24/widgets/primitives.dart';
import 'package:help24/widgets/report_sheet.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// EVERY SHEET WITH A HANDLE CAN BE DRAGGED AWAY BY IT.
///
/// A modal sheet is moved by its own gesture detector, which only wins a drag
/// that no scroll view under the finger wants. A scroll view whose content
/// overflows claims every vertical drag that starts inside it, so these three
/// sheets, which put their handle INSIDE their scroll view, drew the
/// affordance and ignored it: on a phone where the content did not fit, the
/// only way out was Back. Reported on the report sheet, 2026-12-04.
///
/// Each case runs where the content cannot fit: a 360 x 640 phone, and for the
/// sheets with a text field, the keyboard up. That is the condition that
/// broke them. With room to spare they always worked, which is how it went
/// unnoticed.

class _FakeAuth extends AuthProvider {
  @override
  bool get isLoggedIn => true;
  @override
  String? get currentUserId => 'u_viewer';
  @override
  String get currentUserName => 'Viewer';
}

const _keyboard = 300.0;

void _smallPhone(WidgetTester tester, {bool keyboardUp = false}) {
  tester.view.physicalSize = const Size(720, 1280);
  tester.view.devicePixelRatio = 2.0;
  if (keyboardUp) {
    tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard * 2);
  }
  addTearDown(tester.view.reset);
}

Future<void> _open(WidgetTester tester, void Function(BuildContext) present) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<AuthProvider>.value(
      value: _FakeAuth(),
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(onPressed: () => present(context), child: const Text('open')),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  expect(find.byType(SheetHandle), findsOneWidget);
}

/// A drag that starts on the handle, long and quick enough to be a dismissal.
Future<void> _dragHandleAway(WidgetTester tester) async {
  await tester.drag(find.byType(SheetHandle), const Offset(0, 500));
  await tester.pumpAndSettle();
}

/// A short, slow drag: let go early and the sheet snaps back up.
Future<void> _nudgeHandle(WidgetTester tester) async {
  await tester.timedDrag(find.byType(SheetHandle), const Offset(0, 40), const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

void _openApply(BuildContext context) {
  // As post_flows presents it: the caller lifts the sheet above the keyboard.
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheet) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheet).bottom),
      child: ApplicationModal(title: 'Fix my sink', type: 'request', onSubmit: (_) async {}),
    ),
  );
}

final _longRestriction = AccountRestriction.fromJson({
  'id': '11111111-1111-4111-8111-111111111111',
  'kind': 'suspension',
  'reason': List.filled(40, 'Repeated requests to pay outside Help24.').join(' '),
  'starts_at': '2026-09-27T08:00:00Z',
  'ends_at': '2026-10-04T08:00:00Z',
  'reference': '11111111',
});

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('the report sheet', () {
    void present(BuildContext context) =>
        ReportSheet.show(context, ReportTarget.post(postId: 'p-1', title: 'Fix my sink'));

    testWidgets('is dragged away by its handle when the form does not fit', (tester) async {
      _smallPhone(tester, keyboardUp: true);
      await _open(tester, present);
      await _dragHandleAway(tester);
      expect(find.byType(ReportSheet), findsNothing);
    });

    testWidgets('snaps back when let go early', (tester) async {
      _smallPhone(tester, keyboardUp: true);
      await _open(tester, present);
      await _nudgeHandle(tester);
      expect(find.byType(ReportSheet), findsOneWidget);
    });
  });

  group('the restriction explainer', () {
    void present(BuildContext context) => RestrictionExplainerSheet.show(context, _longRestriction);

    testWidgets('is dragged away by its handle when a long reason does not fit', (tester) async {
      expect(_longRestriction, isNotNull);
      _smallPhone(tester);
      await _open(tester, present);
      await _dragHandleAway(tester);
      expect(find.byType(RestrictionExplainerSheet), findsNothing);
    });

    testWidgets('snaps back when let go early', (tester) async {
      _smallPhone(tester);
      await _open(tester, present);
      await _nudgeHandle(tester);
      expect(find.byType(RestrictionExplainerSheet), findsOneWidget);
    });
  });

  group('the apply / offer sheet', () {
    testWidgets('is dragged away by its handle with the keyboard up', (tester) async {
      _smallPhone(tester, keyboardUp: true);
      await _open(tester, _openApply);
      await _dragHandleAway(tester);
      expect(find.byType(ApplicationModal), findsNothing);
    });

    testWidgets('snaps back when let go early', (tester) async {
      _smallPhone(tester, keyboardUp: true);
      await _open(tester, _openApply);
      await _nudgeHandle(tester);
      expect(find.byType(ApplicationModal), findsOneWidget);
    });

    testWidgets('does not add the keyboard height a second time inside the sheet', (tester) async {
      _smallPhone(tester, keyboardUp: true);
      await _open(tester, _openApply);
      // post_flows already lifts the sheet above the keyboard. When the sheet
      // padded itself by the keyboard as well, that blank went into its
      // scroll content and the form scrolled a keyboard's height too far.
      final body = tester.state<ScrollableState>(
        find.descendant(of: find.byType(ApplicationModal), matching: find.byType(Scrollable)).first,
      );
      expect(body.position.maxScrollExtent, lessThan(_keyboard / 2));
    });
  });
}
