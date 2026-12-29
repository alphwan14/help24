import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/screens/payment_screen.dart';
import 'package:help24/services/mpesa_service.dart';
import 'package:help24/theme/app_theme.dart';
import 'package:help24/utils/mpesa_failure_copy.dart';
import 'package:help24/utils/one_at_a_time.dart';
import 'package:help24/utils/payment_copy.dart';
import 'package:help24/utils/phone_utils.dart';
import 'package:help24/widgets/pay_carrier.dart';

/// One page from the price to the receipt. The amount never leaves it, nothing
/// on it moves, and it says only what M-Pesa has actually said.
void main() {
  // The real typeface. The test one is twice as wide, and half of this file is
  // about what fits.
  setUpAll(() async {
    final inter = FontLoader('Inter');
    for (final weight in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      final bytes = File('assets/fonts/Inter-$weight.ttf').readAsBytesSync();
      inter.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await inter.load();
  });
  setUp(OneAtATime.resetForTest);

  PaymentQuote quote({int job = 3000, int fee = 150, bool awaiting = false}) =>
      PaymentQuote(
        jobAmount: job,
        fee: fee,
        total: job + fee,
        isRepeat: false,
        awaitingProvider: awaiting,
      );
  const started = PaymentInitResult(
      message: 'ok', transactionId: 't1', checkoutRequestId: 'c1');
  const pending = PaymentStatusResult(status: 'pending');
  const paid = PaymentStatusResult(status: 'paid', mpesaReceipt: 'TL47XK9QPA');
  const cancelled = PaymentStatusResult(
      status: 'failed', failureReason: 'Request cancelled by user');

  late List<int?> asked;
  late PaymentStatusResult answer;
  late PaymentQuote price;
  setUp(() {
    asked = [];
    answer = pending;
    price = quote();
  });

  Future<void> open(
    WidgetTester tester, {
    Future<PaymentInitResult> Function()? start,
    Future<PaymentQuote> Function()? load,
    Future<PaymentStatusResult> Function()? poll,
    MaterialsAdvanceQuote? advance,
    double textScale = 1,
    Size size = const Size(360, 760),
    bool still = false,
    ThemeData? theme,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: theme ?? AppTheme.lightTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: still,
        ),
        child: child!,
      ),
      home: PaymentScreen(
        postId: 'p1',
        postTitle: 'Fix a leaking kitchen sink',
        amount: price.jobAmount.toDouble(),
        buyerUserId: 'me',
        buyerPhone: '254712345678',
        fetchQuote: ({required postId, required userId}) =>
            load == null ? Future.value(price) : load(),
        fetchAdvance: ({required postId, required userId}) =>
            Future.value(advance),
        startPayment: ({
          required postId,
          required buyerUserId,
          required buyerPhone,
          materialsAdvance = false,
          expectedTotal,
        }) {
          asked.add(expectedTotal);
          return start == null ? Future.value(started) : start();
        },
        pollStatus: (_) => poll == null ? Future.value(answer) : poll(),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  /// Lets a change finish. The moving line never settles, so no pumpAndSettle.
  Future<void> rest(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
  }

  Future<void> pay(WidgetTester tester) async {
    await tester.tap(find.byType(PayCarrier));
    await rest(tester);
  }

  /// One look at the payment, five seconds later.
  Future<void> look(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await rest(tester);
  }

  /// The words a person can actually see.
  String page(WidgetTester tester) => [
        for (final e in find.byType(Text).evaluate())
          if (find
              .ancestor(
                  of: find.byWidget(e.widget),
                  matching: find.byType(FadeTransition))
              .evaluate()
              .every((f) => (f.widget as FadeTransition).opacity.value > 0.5))
            (e.widget as Text).data ?? '',
      ].join('\n');

  Rect at(WidgetTester tester, Finder f) => tester.getRect(f);
  double lineHeight(WidgetTester tester) => tester
      .getSize(find
          .descendant(
              of: find.byType(PayCarrier), matching: find.byType(Material))
          .first)
      .height;

  testWidgets('the amount and the button stay put from the price to the receipt',
      (tester) async {
    await open(tester);
    final total = find.text('KES 3,150');
    final amount = at(tester, total), button = at(tester, find.byType(PayCarrier));
    void same(String when) {
      expect(at(tester, total), amount, reason: when);
      expect(at(tester, find.byType(PayCarrier)), button, reason: when);
      expect(tester.takeException(), isNull, reason: when);
    }

    expect(find.text('Pay KES 3,150'), findsOneWidget);
    expect(page(tester), contains(PayCopy.readyDetail('0712 345 678')));

    final reply = Completer<PaymentInitResult>();
    await open(tester, start: () => reply.future);
    await pay(tester);
    same('contacting');
    expect(page(tester), contains(PayCopy.contactingTitle));
    expect(lineHeight(tester), 6);

    reply.complete(started);
    await rest(tester);
    same('prompt sent');
    expect(page(tester), contains(PayCopy.pinTitle));
    expect(find.text('Cancel'), findsNothing);

    await tester.pump(const Duration(seconds: 2));
    await rest(tester);
    same('prompt open');
    expect(page(tester), contains(PayCopy.pinTitle));
    expect(find.text('Cancel'), findsOneWidget);

    for (var i = 0; i < 4; i++) {
      await look(tester);
    }
    same('waiting');
    expect(page(tester), contains(PayCopy.waitingTitle));

    answer = paid;
    await look(tester);
    same('held');
    final words = page(tester);
    expect(words, contains('KES 3,150 held by Help24'));
    expect(words, contains('Total secured'));
    expect(words, contains('M-Pesa receipt TL47XK9QPA'));
    expect(words, contains('Done'));
    expect(asked, [3150]);
  });

  testWidgets('nothing on it claims to know how far along M-Pesa is',
      (tester) async {
    await open(tester);
    await pay(tester);
    for (var i = 0; i < 6; i++) {
      final words = page(tester);
      expect(words, isNot(contains('%')));
      expect(words.toLowerCase(), isNot(contains('pin entered')));
      expect(words.toLowerCase(), isNot(contains('processing')));
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await look(tester);
    }
  });

  testWidgets('two quick taps start one payment', (tester) async {
    final reply = Completer<PaymentInitResult>();
    await open(tester, start: () => reply.future);
    await tester.tap(find.byType(PayCarrier));
    await tester.tap(find.byType(PayCarrier));
    await rest(tester);
    await tester.tap(find.byType(PayCarrier));
    await rest(tester);
    expect(asked, [3150]);
    reply.complete(started);
    await rest(tester);
  });

  testWidgets('a payment that failed says why, and is paid again from the page',
      (tester) async {
    await open(tester);
    final button = at(tester, find.byType(PayCarrier));
    await pay(tester);
    answer = cancelled;
    await look(tester);
    expect(page(tester),
        contains(MpesaFailureCopy.forResult('Request cancelled by user')));
    expect(find.text('Pay KES 3,150'), findsOneWidget);
    expect(at(tester, find.byType(PayCarrier)), button);

    answer = pending;
    await pay(tester);
    expect(asked, [3150, 3150]);
    expect(page(tester), contains(PayCopy.pinTitle));
    expect(page(tester), isNot(contains('You cancelled')));
    answer = paid;
    await look(tester);
    expect(page(tester), contains('KES 3,150 held by Help24'));
  });

  testWidgets('a total that changed is shown before it is paid', (tester) async {
    var first = true;
    await open(tester, start: () {
      if (!first) return Future.value(started);
      first = false;
      price = quote(job: 3500, fee: 175);
      return Future.error(MpesaException('PRICE_CHANGED', statusCode: 409));
    });
    await pay(tester);
    expect(page(tester), contains('The total for this job has changed.'));
    expect(find.text('KES 3,675'), findsOneWidget);
    expect(find.text('Pay KES 3,675'), findsOneWidget);
    await pay(tester);
    expect(asked, [3150, 3675]);
  });

  testWidgets('a price that arrives late never changes under a payment',
      (tester) async {
    final late = Completer<PaymentQuote>();
    var loads = 0;
    await open(tester,
        load: () => ++loads == 2 ? late.future : Future.value(price));
    await pay(tester);
    answer = cancelled;
    await look(tester);
    answer = pending;
    await pay(tester);
    late.complete(quote(job: 9000, fee: 450));
    await rest(tester);
    expect(find.text('KES 3,150'), findsOneWidget);
    expect(find.text('KES 9,450'), findsNothing);
  });

  testWidgets('an answer about the first try does not end the second',
      (tester) async {
    final slow = Completer<PaymentStatusResult>();
    var polls = 0;
    await open(tester,
        poll: () => ++polls == 1 ? slow.future : Future.value(pending));
    await pay(tester);
    await look(tester); // asks, and waits for `slow`
    await tester.tap(find.text('Cancel'));
    await rest(tester);
    expect(page(tester), contains(PayCopy.readyTitle(advance: false)));
    await pay(tester);
    slow.complete(cancelled);
    await rest(tester);
    expect(page(tester), contains(PayCopy.pinTitle));
    expect(asked, [3150, 3150]);
  });

  testWidgets('Cancel cannot undo a payment that has just gone through',
      (tester) async {
    await open(tester);
    await pay(tester);
    await tester.pump(const Duration(seconds: 2));
    await rest(tester);
    final cancel = tester.getCenter(find.text('Cancel'));
    answer = paid;
    // Stop on the frame the answer lands, with Cancel still fading.
    for (var i = 0; i < 60 && !page(tester).contains('Total secured'); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.tapAt(cancel);
    await rest(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Pay KES 3,150'), findsNothing);
  });

  testWidgets('no answer in two minutes is not called a failure', (tester) async {
    await open(tester);
    await pay(tester);
    for (var i = 0; i < 26; i++) {
      await look(tester);
    }
    final words = page(tester);
    expect(words, contains(PayCopy.expiredTitle));
    expect(words, contains("don't pay again"));
    expect(find.text('Pay KES 3,150'), findsOneWidget);
  });

  testWidgets('nothing can be paid before the provider says yes', (tester) async {
    price = quote(awaiting: true);
    await open(tester);
    expect(page(tester), contains(PayCopy.notYetTitle));
    expect(page(tester), isNot(contains('An M-Pesa prompt will be sent')));
    await pay(tester);
    expect(asked, isEmpty);
  });

  testWidgets('no price, no payment, and a way to ask again', (tester) async {
    var ok = false;
    await open(tester,
        load: () => ok ? Future.value(price) : Future.error('offline'));
    await pay(tester);
    expect(asked, isEmpty);
    ok = true;
    await tester.tap(find.text('Try again'));
    await rest(tester);
    expect(find.text('Pay KES 3,150'), findsOneWidget);
  });

  testWidgets('the materials choice is fixed once the payment starts',
      (tester) async {
    price = quote(job: 20000, fee: 1000);
    await open(
      tester,
      advance: const MaterialsAdvanceQuote(
          available: true,
          jobAmount: 20000,
          advanceAmount: 6000,
          percent: 30,
          minJobAmount: 10000),
    );
    bool on() => tester.widget<Switch>(find.byType(Switch)).value;
    await tester.tap(find.byType(Switch));
    await rest(tester);
    expect(on(), isTrue);
    expect(page(tester), contains(PayCopy.readyTitle(advance: true)));
    await pay(tester);
    await tester.tap(find.byType(Switch), warnIfMissed: false);
    await rest(tester);
    expect(on(), isTrue);
  });

  for (final (name, size, scale) in [
    ('a small phone with double-size text', const Size(320, 640), 2.0),
    ('a phone on its side', const Size(760, 360), 1.0),
    ('a phone on its side with double-size text', const Size(640, 320), 2.0),
  ]) {
    testWidgets('fits $name', (tester) async {
      await open(tester, size: size, textScale: scale, theme: AppTheme.darkTheme);
      Future<void> press(Finder f) async {
        await tester.ensureVisible(f);
        await tester.pump();
        await tester.tap(f);
        await rest(tester);
      }

      await press(find.byType(PayCarrier));
      expect(asked, [3150]);
      answer = const PaymentStatusResult(status: 'failed', failureReason: '1037');
      await look(tester);
      expect(tester.takeException(), isNull);
      answer = pending;
      await press(find.byType(PayCarrier));
      answer = paid;
      await look(tester);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Done'));
      expect(find.text('Done').hitTestable(), findsOneWidget);
    });
  }

  testWidgets('with animations off the line rests in the middle', (tester) async {
    await open(tester, still: true);
    await pay(tester);
    expect(lineHeight(tester), 6);
    expect(
      find.descendant(
          of: find.byType(PayCarrier),
          matching: find
              .byWidgetPredicate((w) => w is CustomPaint && w.painter != null)),
      paints..rrect(rrect: RRect.fromRectAndRadius(
          const Rect.fromLTWH(320 * 0.35, 0, 320 * 0.3, 6),
          const Radius.circular(3))),
    );
  });

  testWidgets('a screen reader hears each step, and the button only as a button',
      (tester) async {
    final handle = tester.ensureSemantics();
    await open(tester);
    expect(
      tester.getSemantics(find.byType(PayCarrier)),
      matchesSemantics(
        label: 'Pay KES 3,150',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
      ),
    );
    await pay(tester);
    expect(find.bySemanticsLabel(RegExp('Pay KES')), findsNothing);
    expect(find.bySemanticsLabel(RegExp(PayCopy.pinTitle)), findsWidgets);
    handle.dispose();
  });

  test('numbers are written the way people here write them', () {
    expect(localPhone('254712345678'), '0712 345 678');
    expect(localPhone('+254 112 345 678'), '0112 345 678');
    expect(localPhone('0712345678'), '0712 345 678');
    expect(localPhone('12'), '12');
  });
}
