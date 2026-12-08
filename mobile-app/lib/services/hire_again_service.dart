import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../config/api_config.dart';
import 'api_client.dart';

/// Hire again: send a new job straight to a provider you have already
/// finished a paid job with. They accept or decline; then it is paid and
/// protected like any job, at the lower repeat-job fee (3%, at most KES 500).
/// Every call goes through the Help24 API (NestJS-first rule).
///
/// Backend: backend/src/jobs/hire-again.service.ts.

/// The last finished job with a provider: what "Hire again" fills in.
class HireAgainLastJob {
  final String postId;
  final String title;
  final String? description;
  final String category;
  final String location;

  /// What the customer paid for the work last time (job amount, no fee).
  final int amount;
  final DateTime? paidAt;
  final String? providerName;

  const HireAgainLastJob({
    required this.postId,
    required this.title,
    required this.description,
    required this.category,
    required this.location,
    required this.amount,
    required this.paidAt,
    required this.providerName,
  });

  factory HireAgainLastJob.fromJson(Map<String, dynamic> j) => HireAgainLastJob(
        postId: j['post_id'] as String? ?? '',
        title: j['title'] as String? ?? '',
        description: j['description'] as String?,
        category: j['category'] as String? ?? '',
        location: j['location'] as String? ?? '',
        amount: (j['amount'] as num?)?.round() ?? 0,
        paidAt: DateTime.tryParse(j['paid_at'] as String? ?? ''),
        providerName: (j['provider_name'] as String?)?.trim().isEmpty ?? true
            ? null
            : (j['provider_name'] as String).trim(),
      );
}

/// GET /jobs/hire-again/options: can this provider be hired again.
class HireAgainOptions {
  final bool available;
  final HireAgainLastJob? lastJob;

  /// A request to them that is still waiting for an answer.
  final String? pendingPostId;

  const HireAgainOptions({required this.available, this.lastJob, this.pendingPostId});

  static const none = HireAgainOptions(available: false);

  factory HireAgainOptions.fromJson(Map<String, dynamic> j) {
    final last = j['last_job'];
    return HireAgainOptions(
      available: j['available'] == true && last is Map<String, dynamic>,
      lastJob: last is Map<String, dynamic> ? HireAgainLastJob.fromJson(last) : null,
      pendingPostId: j['pending_post_id'] as String?,
    );
  }
}

/// One person on My providers.
class MyProvider {
  final String providerId;
  final String? name;
  final String? avatarUrl;
  final String? profession;

  /// The customer's own private label ("Kamau, fundi wa maji"). Only they see
  /// it, and it is always shown BESIDE the real name, never instead of it.
  final String? label;

  /// Hired only: how many finished jobs together, and the last one.
  final int jobsTogether;
  final String? lastJobPostId;
  final String? lastJobTitle;
  final int? lastJobAmount;
  final DateTime? lastJobAt;

  /// A request to them still waiting for an answer.
  final String? pendingPostId;

  const MyProvider({
    required this.providerId,
    this.name,
    this.avatarUrl,
    this.profession,
    this.label,
    this.jobsTogether = 0,
    this.lastJobPostId,
    this.lastJobTitle,
    this.lastJobAmount,
    this.lastJobAt,
    this.pendingPostId,
  });

  bool get hired => jobsTogether > 0;
  String get displayName => (name == null || name!.isEmpty) ? 'Provider' : name!;

  factory MyProvider.fromJson(Map<String, dynamic> j) {
    final last = j['last_job'] is Map<String, dynamic> ? j['last_job'] as Map<String, dynamic> : null;
    String? s(Object? v) => (v is String && v.trim().isNotEmpty) ? v.trim() : null;
    return MyProvider(
      providerId: j['provider_id'] as String? ?? '',
      name: s(j['name']),
      avatarUrl: s(j['avatar_url']),
      profession: s(j['profession']),
      label: s(j['label']),
      jobsTogether: (j['jobs_together'] as num?)?.toInt() ?? 0,
      lastJobPostId: s(last?['post_id']),
      lastJobTitle: s(last?['title']),
      lastJobAmount: (last?['amount'] as num?)?.round(),
      lastJobAt: DateTime.tryParse(last?['paid_at'] as String? ?? ''),
      pendingPostId: s(j['pending_post_id']),
    );
  }
}

/// GET /jobs/my-providers.
class MyProviders {
  final List<MyProvider> hired;
  final List<MyProvider> saved;
  const MyProviders({required this.hired, required this.saved});

  bool get isEmpty => hired.isEmpty && saved.isEmpty;

  factory MyProviders.fromJson(Map<String, dynamic> j) {
    List<MyProvider> list(Object? v) => [
          if (v is List)
            for (final e in v)
              if (e is Map<String, dynamic>) MyProvider.fromJson(e),
        ].where((p) => p.providerId.isNotEmpty).toList();
    return MyProviders(hired: list(j['hired']), saved: list(j['saved']));
  }
}

/// Where a Hire again request stands (lifecycle `hire_again.state`).
enum HireAgainState { awaitingProvider, accepted, declined, withdrawn }

HireAgainState? hireAgainStateFromWire(String? s) => switch (s) {
      'awaiting_provider' => HireAgainState.awaitingProvider,
      'accepted' => HireAgainState.accepted,
      'declined' => HireAgainState.declined,
      'withdrawn' => HireAgainState.withdrawn,
      _ => null,
    };

/// The reserved attribute the backend puts on a Hire again request.
const String kHireAgainAttributeKey = '_hire_again';

/// Whether a post is a Hire again request, from its attributes alone. Cheap
/// and offline; the state itself needs the server ([HireAgainService.stateOf]).
bool isHireAgainPost(Map<String, dynamic> attributes) =>
    attributes[kHireAgainAttributeKey] is Map;

/// What the post itself already says about a Hire again request: a decline
/// or a withdrawal is written into its marker (`closed`, backend
/// jobs/hire-again.ts, the same field the server reads), so those two are
/// known on the job screen's first frame instead of after the lifecycle call
/// (seen on the S20+: a blank bar for ~4 s, then "They can't take this one").
/// Null while the request is open: waiting vs accepted needs the server.
HireAgainState? hireAgainStateFromAttributes(Map<String, dynamic> attributes) {
  final marker = attributes[kHireAgainAttributeKey];
  if (marker is! Map) return null;
  return switch (marker['closed']) {
    'declined' => HireAgainState.declined,
    'withdrawn' => HireAgainState.withdrawn,
    _ => null,
  };
}

/// A refusal or failure. [userMessage] is set when the server said something
/// a person can act on (already asked, not finished yet); the screen shows
/// it as written. Otherwise the screen maps [cause] through ErrorMapper.
class HireAgainException implements Exception {
  final String? userMessage;
  final Object? cause;
  final int? statusCode;
  const HireAgainException({this.userMessage, this.cause, this.statusCode});
  @override
  String toString() => 'HireAgainException(${statusCode ?? '-'}): ${cause ?? userMessage}';
}

class HireAgainService {
  HireAgainService._();

  static const Duration _timeout = Duration(seconds: 30);

  static Future<HireAgainOptions> options({
    required String userId,
    required String providerId,
  }) async {
    final uri = Uri.parse('${ApiConfig.hireAgain}/options')
        .replace(queryParameters: {'user_id': userId, 'provider_id': providerId});
    final response = await _send(() => api.get(uri));
    return HireAgainOptions.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
  }

  /// My providers: people hired before, then saved providers not yet hired.
  static Future<MyProviders> myProviders({required String userId}) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}/jobs/my-providers')
        .replace(queryParameters: {'user_id': userId});
    final response = await _send(() => api.get(uri));
    return MyProviders.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
  }

  /// The caller's private label for a provider; empty clears it. Returns the
  /// saved label, or null when cleared.
  static Future<String?> setLabel({
    required String userId,
    required String providerId,
    required String label,
  }) async {
    final response = await _send(() => api.put(
          Uri.parse('${ApiConfig.baseUrl}/jobs/provider-label'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'user_id': userId, 'provider_id': providerId, 'label': label.trim()}),
        ));
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    final saved = json['label'];
    return saved is String && saved.isNotEmpty ? saved : null;
  }

  /// Send the request. Returns the new job's post id.
  static Future<String> request({
    required String userId,
    required String fromPostId,
    required String title,
    required String description,
    required int price,
    required String urgency,
  }) async {
    final response = await _send(() => api.post(
          Uri.parse(ApiConfig.hireAgain),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'client_user_id': userId,
            'from_post_id': fromPostId,
            'title': title,
            if (description.trim().isNotEmpty) 'description': description.trim(),
            'price': price,
            'urgency': urgency,
          }),
        ));
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    return json['post_id'] as String? ?? '';
  }

  /// The provider says yes, at the asked price or [price]. Returns the agreed price.
  static Future<int> accept({
    required String postId,
    required String providerUserId,
    int? price,
  }) async {
    final response = await _send(() => api.post(
          Uri.parse('${ApiConfig.baseUrl}/jobs/$postId/hire-again/accept'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'provider_user_id': providerUserId,
            if (price != null) 'price': price,
          }),
        ));
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    return (json['price'] as num?)?.round() ?? price ?? 0;
  }

  /// The provider declines, or the customer withdraws.
  static Future<HireAgainState> close({
    required String postId,
    required String userId,
  }) async {
    final response = await _send(() => api.post(
          Uri.parse('${ApiConfig.baseUrl}/jobs/$postId/hire-again/close'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'user_id': userId}),
        ));
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    return json['closed'] == 'declined' ? HireAgainState.declined : HireAgainState.withdrawn;
  }

  /// The request's state, from the job's lifecycle. Null when the post is not
  /// a Hire again request.
  static Future<HireAgainState?> stateOf({
    required String postId,
    required String userId,
  }) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}/jobs/$postId/lifecycle')
        .replace(queryParameters: {'user_id': userId});
    final response = await _send(() => api.get(uri));
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    final hire = json['hire_again'];
    if (hire is! Map<String, dynamic>) return null;
    return hireAgainStateFromWire(hire['state'] as String?);
  }

  // ── Internals ──────────────────────────────────────────────────────────────

  static Future<http.Response> _send(Future<http.Response> Function() call) async {
    final http.Response response;
    try {
      response = await call().timeout(_timeout);
    } catch (e) {
      debugPrint('[HireAgain] network error: $e');
      throw HireAgainException(cause: e);
    }
    if (response.statusCode >= 200 && response.statusCode < 300) return response;
    debugPrint('[HireAgain] ${response.statusCode} ${response.body}');
    throw HireAgainException(
      userMessage: _authoredCopy(response.body),
      cause: 'HTTP ${response.statusCode}',
      statusCode: response.statusCode,
    );
  }

  /// The server's refusals that a person can act on, in Help24's words. The
  /// server's own text is never shown; anything not listed here is left to
  /// ErrorMapper by the screen.
  static String? _authoredCopy(String body) {
    String message = '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['message'] is String) message = decoded['message'] as String;
    } catch (_) {
      return null;
    }
    if (message.contains('HIRE_AGAIN_PENDING')) {
      return 'You already sent them a request. Wait for their answer, or withdraw it first.';
    }
    if (message.contains('HIRE_AGAIN_NOT_YET')) {
      return 'You can hire someone again once a job with them is finished and paid through Help24.';
    }
    if (message.contains('HIRE_AGAIN_PAID')) {
      return 'This job has been paid for, so it can no longer be withdrawn here. Open the job to sort it out.';
    }
    if (message.contains('ACCOUNT_RESTRICTED')) return null; // ErrorMapper owns this one
    if (message.contains('Care check') || message.contains('verified their ID')) {
      return 'This provider needs to finish their verification before they can be hired for this work.';
    }
    if (message.contains('withdrew this request')) return 'The customer withdrew this request.';
    if (message.contains('was declined')) return 'This request was declined.';
    if (message.contains('no longer be accepted') || message.contains('no longer be changed')) {
      return 'This request has already been answered.';
    }
    if (message.contains('no longer on Help24')) return 'This provider is no longer on Help24.';
    return null;
  }
}
