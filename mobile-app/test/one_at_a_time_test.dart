import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:help24/utils/one_at_a_time.dart';

// Owner report (2026-12-14): six taps on a slow network opened the same job
// six times. These pin the rule that stops it everywhere: one run per action
// while it is in flight.
void main() {
  setUp(OneAtATime.resetForTest);

  test('taps while the first run is in flight do nothing', () async {
    final network = Completer<String>();
    var runs = 0;
    Future<String> open() {
      runs++;
      return network.future;
    }

    final first = OneAtATime.run('open-post:p1', open);
    final second = OneAtATime.run('open-post:p1', open);
    final third = OneAtATime.run('open-post:p1', open);
    expect(OneAtATime.isRunning('open-post:p1'), isTrue);
    network.complete('page');
    expect(await first, 'page');
    expect(await second, isNull);
    expect(await third, isNull);
    expect(runs, 1);
    expect(OneAtATime.isRunning('open-post:p1'), isFalse);
  });

  test('different actions do not block each other', () async {
    final a = Completer<int>();
    final b = OneAtATime.run('open-post:p2', () async => 2);
    final runA = OneAtATime.run('open-post:p1', () => a.future);
    expect(await b, 2);
    a.complete(1);
    expect(await runA, 1);
  });

  test('a failed run releases its key, so the next tap can try again', () async {
    await expectLater(
      OneAtATime.run<void>('pay:p1', () async => throw Exception('offline')),
      throwsException,
    );
    expect(OneAtATime.isRunning('pay:p1'), isFalse);
    expect(await OneAtATime.run('pay:p1', () async => 'paid'), 'paid');
  });
}
