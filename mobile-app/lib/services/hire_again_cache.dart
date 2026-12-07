import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/post_model.dart';
import 'hire_again_service.dart';

/// WHETHER A PROVIDER CAN BE HIRED AGAIN IS KNOWN BEFORE THEIR FINISHED JOB OPENS.
///
/// A finished job's bottom bar is "Hire <name> again" or "Payment Secured",
/// and only the server knows which. The job screen used to ask after it
/// opened, so every finished job showed a spinner, then "Payment Secured",
/// then "Hire again" (owner report from the S20+, 2026-12-07). Now My posts
/// (built at startup, inside Activity's IndexedStack) warms this cache for
/// every finished job it lists, and the job screen reads it on its first
/// frame. The screen still asks again in the background; that answer only
/// changes the bar if something really changed.
///
/// Keyed by viewer and provider, so an account switch never reads another
/// account's answers. Only answers are cached: a failed ask is not stored, so
/// it is asked again next time.
class HireAgainCache {
  HireAgainCache._(this._ask);

  static final HireAgainCache instance = HireAgainCache._(
    (userId, providerId) => HireAgainService.options(userId: userId, providerId: providerId),
  );

  /// A cache that asks [ask] instead of the server (test/hire_again_cache_test.dart).
  @visibleForTesting
  factory HireAgainCache.withAsk(
          Future<HireAgainOptions> Function(String userId, String providerId) ask) =>
      HireAgainCache._(ask);

  final Future<HireAgainOptions> Function(String userId, String providerId) _ask;

  final Map<String, HireAgainOptions> _known = {};
  final Map<String, Future<HireAgainOptions?>> _asking = {};

  /// Bumped by [forgetAll], so an answer that was already on its way when a
  /// request was sent or answered is not stored over the change.
  int _generation = 0;

  static String _key(String userId, String providerId) => '$userId|$providerId';

  /// The last answer for this pair, or null when there is none yet.
  HireAgainOptions? peek(String userId, String providerId) =>
      _known[_key(userId, providerId)];

  /// Asks the server (one request per pair at a time) and remembers the
  /// answer. Null when the ask failed.
  Future<HireAgainOptions?> fetch(String userId, String providerId) {
    final key = _key(userId, providerId);
    final asking = _asking[key];
    if (asking != null) return asking;
    final generation = _generation;
    late final Future<HireAgainOptions?> future;
    future = _ask(userId, providerId).then<HireAgainOptions?>((options) {
      if (generation == _generation) _known[key] = options;
      return options;
    }).catchError((Object e) {
      debugPrint('[HireAgain] options failed provider=$providerId: $e');
      return null;
    }).whenComplete(() {
      if (identical(_asking[key], future)) _asking.remove(key);
    });
    _asking[key] = future;
    return future;
  }

  /// Asks, in the background, about every provider of [userId]'s finished
  /// jobs in [posts] that is not known yet.
  void warmFromPosts(String userId, Iterable<PostModel> posts) {
    if (userId.isEmpty) return;
    final providers = <String>{
      for (final p in posts)
        if (p.status == 'completed' &&
            p.authorUserId == userId &&
            (p.selectedProviderUserId ?? '').isNotEmpty)
          p.selectedProviderUserId!,
    };
    for (final providerId in providers) {
      if (peek(userId, providerId) == null) unawaited(fetch(userId, providerId));
    }
  }

  /// A request was sent, answered or withdrawn: every answer may be stale.
  /// Each is asked again at once, in the background, so the next finished
  /// job opened is still known on its first frame.
  void forgetAll() {
    _generation++;
    final stale = {..._known.keys, ..._asking.keys};
    _known.clear();
    // Answers already on their way predate the change: ask afresh.
    _asking.clear();
    for (final key in stale) {
      final bar = key.indexOf('|');
      if (bar > 0) unawaited(fetch(key.substring(0, bar), key.substring(bar + 1)));
    }
  }
}
