import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/models/chat_person.dart';
import 'package:help24/models/job_lifecycle.dart';
import 'package:help24/screens/approve_or_dispute_screen.dart';
import 'package:help24/services/chat_store.dart';
import 'package:help24/services/jobs_service.dart';
import 'package:help24/theme/app_theme.dart';
import 'package:help24/utils/one_at_a_time.dart';
import 'package:help24/widgets/release_step.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/chat_store_harness.dart';

/// Money leaves on the second tap, never the first, and what the page says
/// afterwards is what happened.
void main() {
  setUp(OneAtATime.resetForTest);

  JobLifecycle job({String completion = 'pending_approval', Map<String, dynamic>? advance}) =>
      JobLifecycle.fromJson({
        'post': {
          'id': 'p1',
          'title': 'Fix a leaking kitchen sink',
          'price': 3000,
          'status': 'assigned',
          'author_user_id': 'me',
          'selected_provider_id': 'grace',
        },
        'viewer_role': 'client',
        'payment': {'transaction_id': 't1', 'status': 'paid', 'amount': 3000, 'total_paid': 3150},
        'completion': {'id': 'c1', 'status': completion},
        if (advance != null) 'materials_advance': advance,
      });

  Future<void> open(
    WidgetTester tester, {
    required Future<void> Function() approve,
    Future<JobLifecycle> Function()? load,
    double textScale = 1,
    Size size = const Size(400, 800),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Builder(
        builder: (context) => Center(
          child: TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => ApproveOrDisputeScreen(
                postId: 'p1',
                clientUserId: 'me',
                loadJob: ({required postId, required userId}) =>
                    load == null ? Future.value(job()) : load(),
                approveJob: ({required postId, required clientUserId}) => approve(),
              ),
            )),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  /// The words on screen that a person can actually see.
  bool sees(WidgetTester tester, String text) {
    final f = find.text(text);
    if (f.evaluate().isEmpty) return false;
    var shown = 1.0;
    for (final e in find.ancestor(of: f, matching: find.byType(FadeTransition)).evaluate()) {
      shown *= (e.widget as FadeTransition).opacity.value;
    }
    return shown > 0.5;
  }

  const question = 'Release KES 3,000 to your provider?';

  testWidgets('the first tap asks, and nothing is sent', (tester) async {
    var sent = 0;
    await open(tester, approve: () async => sent++);
    expect(sees(tester, question), isFalse);

    await tester.tap(find.text('Approve and release'));
    await tester.pumpAndSettle();
    expect(sees(tester, question), isTrue);
    expect(sees(tester, "Once it is sent, it can't be pulled back."), isTrue);
    expect(find.text('Release KES 3,000'), findsOneWidget);
    expect(sent, 0);
  });

  testWidgets('a double tap does not answer the question it opened', (tester) async {
    var sent = 0;
    await open(tester, approve: () async => sent++);
    final at = tester.getCenter(find.text('Approve and release'));
    await tester.tapAt(at);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(at);
    }
    await tester.pumpAndSettle();
    expect(sent, 0);
    expect(sees(tester, question), isTrue);
  });

  testWidgets('the second tap releases once, and the page says so in place', (tester) async {
    var sent = 0;
    final server = Completer<void>();
    await open(tester, approve: () {
      sent++;
      return server.future;
    });
    final row = tester.getRect(find.byType(ReleaseStep));
    await tester.tap(find.text('Approve and release'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Release KES 3,000'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Releasing'), findsOneWidget);
    // White on the theme's near-white track looked like a ring standing still.
    final ring = tester
        .widget<CircularProgressIndicator>(find.byType(CircularProgressIndicator));
    expect(ring.backgroundColor!.a, lessThan(ring.color!.a / 2));
    await tester.tap(find.text('Releasing'), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 400));
    expect(sent, 1);

    server.complete();
    await tester.pumpAndSettle();
    expect(sees(tester, 'Released'), isTrue);
    expect(sees(tester, 'KES 3,000 is on its way to your provider.'), isTrue);
    expect(sees(tester, question), isFalse);
    expect(find.text('Leave a review'), findsOneWidget);
    expect(find.text('Open Dispute'), findsNothing);
    expect(find.text('Fix a leaking kitchen sink'), findsOneWidget);
    // Nothing on the page moved from first look to last.
    expect(tester.getRect(find.byType(ReleaseStep)), row);
  });

  testWidgets('"Not yet" and Back both close the question and stay on the page', (tester) async {
    var sent = 0;
    await open(tester, approve: () async => sent++);
    for (final close in [
      () => tester.tap(find.text('Not yet')),
      () => tester.binding.handlePopRoute(),
    ]) {
      await tester.tap(find.text('Approve and release'));
      await tester.pumpAndSettle();
      await close();
      await tester.pumpAndSettle();
      expect(find.text('Approve and release'), findsOneWidget);
      expect(find.text('Not yet'), findsNothing);
      expect(sees(tester, question), isFalse);
    }
    expect(sent, 0);
    // With no question open, Back leaves as usual.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ApproveOrDisputeScreen), findsNothing);
  });

  Future<void> release(WidgetTester tester) async {
    await tester.tap(find.text('Approve and release'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.textContaining('Release KES').last);
    await tester.pumpAndSettle();
  }

  testWidgets('the answer was lost but the server approved: it says released', (tester) async {
    var approved = false;
    await open(
      tester,
      load: () async => job(completion: approved ? 'approved' : 'pending_approval'),
      approve: () async {
        approved = true;
        throw TimeoutException('no answer');
      },
    );
    await release(tester);
    expect(sees(tester, 'Released'), isTrue);
    expect(find.textContaining('went wrong'), findsNothing);
  });

  testWidgets('it really failed: it says so and can be tried again', (tester) async {
    var tries = 0;
    await open(tester, approve: () async {
      if (++tries == 1) throw TimeoutException('no answer');
    });
    await release(tester);
    expect(find.text('Something went wrong. Please try again.'), findsOneWidget);
    expect(sees(tester, 'Released'), isFalse);
    await release(tester);
    expect(tries, 2);
    expect(sees(tester, 'Released'), isTrue);
  });

  testWidgets('a refusal from the server is not dressed up as a release', (tester) async {
    await open(tester,
        approve: () async => throw JobsException('No pending completion request found for this job.', statusCode: 400));
    await release(tester);
    expect(sees(tester, 'Released'), isFalse);
    expect(find.text('Approve and release'), findsOneWidget);
  });

  testWidgets('an old notification for an approved job offers nothing to release', (tester) async {
    var sent = 0;
    await open(tester, approve: () async => sent++, load: () async => job(completion: 'approved'));
    expect(sees(tester, 'Approved'), isTrue);
    expect(find.text('Approve and release'), findsNothing);
    expect(find.text('Open Dispute'), findsNothing);
    // It does not know where the money is now, so it does not say.
    expect(sees(tester, 'KES 3,000 is on its way to your provider.'), isFalse);
    await tester.tap(find.text('Approved'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(sent, 0);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.byType(ApproveOrDisputeScreen), findsNothing);
  });

  group('the amount named is the amount sent', () {
    double left(Map<String, dynamic>? advance) => job(advance: advance).leftToRelease;

    test('the whole job price, not the total with the fee', () => expect(left(null), 3000));
    test('less materials money that went out, or is going out', () {
      expect(left({'status': 'paid_out', 'amount': 1200}), 1800);
      expect(left({'status': 'sending', 'amount': 1200}), 1800);
    });
    test('an advance never sent is part of the release', () {
      for (final status in ['held', 'cancelled', 'frozen']) {
        expect(left({'status': status, 'amount': 1200}), 3000, reason: status);
      }
    });

    testWidgets('and the question says it is the rest', (tester) async {
      await open(tester,
          approve: () async {},
          load: () async => job(advance: {'status': 'paid_out', 'amount': 1200}));
      await tester.tap(find.text('Approve and release'));
      await tester.pumpAndSettle();
      expect(sees(tester, 'Release the remaining KES 1,800 to your provider?'), isTrue);
      expect(find.text('Release KES 1,800'), findsOneWidget);
    });
  });

  testWidgets('it fits a small phone with the largest text and a long name', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final phase in ReleasePhase.values) {
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        home: MediaQuery(
          data: const MediaQueryData(size: Size(320, 640), textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: ReleaseStep(
                phase: phase,
                amount: 250000,
                provider: 'Wanjiru Nyambura Kamau Electricals',
                onAsk: () {},
                onNotYet: () {},
                onRelease: () {},
              ),
            ),
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull, reason: '$phase');
    }
  });

  testWidgets('a screen reader hears one button, and only the live words', (tester) async {
    final handle = tester.ensureSemantics();
    await open(tester, approve: () async {});
    expect(find.bySemanticsLabel(RegExp('can\'t be pulled back')), findsNothing);
    expect(find.bySemanticsLabel('Approve and release'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Approve and release'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('can\'t be pulled back')), findsOneWidget);
    expect(find.bySemanticsLabel('Release KES 3,000'), findsOneWidget);
    expect(find.bySemanticsLabel('Not yet'), findsOneWidget);
    handle.dispose();
  });

  // Last: it points the chat database at a folder of its own, which every
  // test after it would inherit.
  group('who it goes to', () {
    late Directory dir;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      dir = await useTestChatStore();
    });
    tearDown(() => disposeTestChatStore(dir));

    testWidgets('is named from the chat already on this phone', (tester) async {
      await tester.runAsync(() => ChatStore.instance
          .upsertPeople('me', [const ChatPerson(id: 'grace', name: 'Grace Wanjiku')]));
      await tester.runAsync(() async {
        await open(tester, approve: () async {});
        // The name is read from a real database, outside the test's clock.
        for (var i = 0; i < 100 && find.byType(ReleaseStep).evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.tap(find.text('Approve and release'));
      await tester.pumpAndSettle();
      expect(sees(tester, 'Release KES 3,000 to Grace Wanjiku?'), isTrue);
    });
  });
}
