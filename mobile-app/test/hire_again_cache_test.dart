import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:help24/models/post_model.dart';
import 'package:help24/services/hire_again_cache.dart';
import 'package:help24/services/hire_again_service.dart';

// A finished job's bottom bar must be known on its first frame (owner report,
// 2026-12-07: spinner, then "Payment Secured", then "Hire again"). These pin
// the cache that makes that possible.

PostModel job(String id, {String status = 'completed', String author = 'me', String? provider = 'p1'}) =>
    PostModel(
      id: id,
      title: 'Job $id',
      description: 'desc',
      category: Category.fromName('Other'),
      location: 'Nairobi',
      price: 500,
      urgency: Urgency.flexible,
      type: PostType.request,
      authorUserId: author,
      selectedProviderUserId: provider,
      status: status,
    );

const available = HireAgainOptions(available: true);

void main() {
  test('warming asks once per provider of MY finished jobs, and peek then answers', () async {
    final asked = <String>[];
    final cache = HireAgainCache.withAsk((u, p) async {
      asked.add('$u|$p');
      return available;
    });
    cache.warmFromPosts('me', [
      job('a'),
      job('b'), // same provider: one ask
      job('c', provider: 'p2'),
      job('d', status: 'in_progress', provider: 'p3'), // not finished
      job('e', author: 'someone-else', provider: 'p4'), // not mine
      job('f', provider: null),
    ]);
    expect(cache.peek('me', 'p1'), isNull, reason: 'nothing is known before it answers');
    await pumpEventQueue();
    expect(asked, ['me|p1', 'me|p2']);
    expect(cache.peek('me', 'p1')?.available, isTrue);
    expect(cache.peek('other-account', 'p1'), isNull, reason: 'keyed by viewer');
  });

  test('a screen opened while the warm-up is on its way shares that one request', () async {
    final pending = Completer<HireAgainOptions>();
    var calls = 0;
    final cache = HireAgainCache.withAsk((u, p) {
      calls++;
      return pending.future;
    });
    cache.warmFromPosts('me', [job('a')]);
    final fromScreen = cache.fetch('me', 'p1');
    pending.complete(available);
    expect((await fromScreen)?.available, isTrue);
    expect(calls, 1);
  });

  test('a failed ask is not remembered, and is asked again next time', () async {
    var calls = 0;
    final cache = HireAgainCache.withAsk((u, p) async {
      calls++;
      if (calls == 1) throw Exception('offline');
      return available;
    });
    expect(await cache.fetch('me', 'p1'), isNull);
    expect(cache.peek('me', 'p1'), isNull);
    expect((await cache.fetch('me', 'p1'))?.available, isTrue);
  });

  test('forgetAll asks again at once, and an older answer never lands over the change', () async {
    final answers = <Completer<HireAgainOptions>>[];
    final cache = HireAgainCache.withAsk((u, p) {
      final c = Completer<HireAgainOptions>();
      answers.add(c);
      return c.future;
    });
    final first = cache.fetch('me', 'p1');
    cache.forgetAll(); // a request was sent while the first ask was on its way
    expect(answers, hasLength(2), reason: 'asked afresh straight away');
    answers[0].complete(available); // stale: from before the request
    await first;
    expect(cache.peek('me', 'p1'), isNull);
    answers[1].complete(const HireAgainOptions(available: true, pendingPostId: 'req-1'));
    await pumpEventQueue();
    expect(cache.peek('me', 'p1')?.pendingPostId, 'req-1');
  });

  test('a closed request is known from the post itself; an open one asks the server', () {
    Map<String, dynamic> marker([String? closed]) => {
          '_hire_again': {
            'provider_id': 'p1',
            'from_post_id': 'old',
            'asked_at': '2026-12-05T10:00:00Z',
            if (closed != null) 'closed': closed,
          },
        };
    expect(hireAgainStateFromAttributes(marker('declined')), HireAgainState.declined);
    expect(hireAgainStateFromAttributes(marker('withdrawn')), HireAgainState.withdrawn);
    expect(hireAgainStateFromAttributes(marker()), isNull);
    expect(hireAgainStateFromAttributes(const {}), isNull);
  });
}
