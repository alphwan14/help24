import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

// Backend calls go through the authenticated client: it attaches the Firebase
// ID token the server binds identity from, so the ownership checks in each
// backend service actually mean something. See api_client.dart.
import 'api_client.dart';
import '../config/api_config.dart';
import '../models/job_lifecycle.dart';
import '../models/post_model.dart';

class JobsException implements Exception {
  final String message;
  final int? statusCode;
  JobsException(this.message, {this.statusCode});
  @override
  String toString() => 'JobsException: $message';
}

class JobCompletionStatus {
  final String? id;
  final String? status;
  final String? providerNote;
  final DateTime? createdAt;

  const JobCompletionStatus({
    this.id,
    this.status,
    this.providerNote,
    this.createdAt,
  });

  bool get isPendingApproval => status == 'pending_approval';
  bool get isApproved => status == 'approved';
  bool get isDisputed => status == 'disputed';

  factory JobCompletionStatus.fromJson(Map<String, dynamic> json) {
    return JobCompletionStatus(
      id: json['id'] as String?,
      status: json['status'] as String?,
      providerNote: json['provider_note'] as String?,
      createdAt: json['created_at'] != null
          ? DateTime.tryParse(json['created_at'] as String)
          : null,
    );
  }
}

class JobsService {
  static const Duration _timeout = Duration(seconds: 30);

  /// Provider marks the job as done.
  static Future<String> markComplete({
    required String postId,
    required String providerUserId,
    String? providerNote,
  }) async {
    final body = {
      'post_id': postId,
      'provider_user_id': providerUserId,
      if (providerNote != null && providerNote.isNotEmpty)
        'provider_note': providerNote,
    };

    final response = await api
        .post(
          Uri.parse('${ApiConfig.baseUrl}/jobs/mark-complete'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(_timeout);

    if (response.statusCode == 200 || response.statusCode == 201) {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      return json['completion_id'] as String? ?? '';
    }
    throw _failure(response);
  }

  /// Client approves the completion — triggers payout.
  static Future<void> approve({
    required String postId,
    required String clientUserId,
  }) async {
    final response = await api
        .post(
          Uri.parse('${ApiConfig.baseUrl}/jobs/approve'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'post_id': postId, 'client_user_id': clientUserId}),
        )
        .timeout(_timeout);

    if (response.statusCode == 200 || response.statusCode == 201) return;
    throw _failure(response);
  }

  /// Raise a dispute through the arbitration centre (POST /disputes/create).
  ///
  /// This replaces the legacy POST /jobs/dispute path. Routing through the
  /// arbitration service activates dedupe (one open case per job), anti-spam
  /// rate limiting, post-payout guards, auto-priority from the escrow value,
  /// and the court-thread opener — none of which the legacy path provided.
  ///
  /// [raisedByRole] is 'client' from the approve/dispute screen; the parameter
  /// exists so a provider-initiated dispute can reuse this method later.
  /// Returns the dispute_id (canonical identifier used for deep-link routing).
  static Future<String> dispute({
    required String postId,
    required String clientUserId,
    required String reason,
    String raisedByRole = 'client',
  }) async {
    final response = await api
        .post(
          Uri.parse('${ApiConfig.baseUrl}/disputes/create'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'post_id': postId,
            'raised_by_user_id': clientUserId,
            'raised_by_role': raisedByRole,
            'reason': reason,
          }),
        )
        .timeout(_timeout);

    if (response.statusCode == 200 || response.statusCode == 201) {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      return json['dispute_id'] as String? ?? '';
    }
    throw _failure(response);
  }

  /// Client selects a provider — the ONLY supported path for provider assignment.
  /// Replaces any prior direct-Supabase writes for selected_provider_id.
  static Future<void> selectProvider({
    required String postId,
    required String providerId,
    required String clientUserId,
  }) async {
    debugPrint('[JOBS][SELECT_PROVIDER][REQUEST] postId=$postId providerId=$providerId');

    final response = await api
        .post(
          Uri.parse('${ApiConfig.baseUrl}/jobs/select-provider'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'post_id': postId,
            'provider_id': providerId,
            'client_user_id': clientUserId,
          }),
        )
        .timeout(_timeout);

    if (response.statusCode == 200 || response.statusCode == 201) {
      debugPrint('[JOBS][SELECT_PROVIDER][SUCCESS] postId=$postId providerId=$providerId');
      return;
    }

    final failure = _failure(response);
    debugPrint('[JOBS][SELECT_PROVIDER][ERROR] postId=$postId status=${response.statusCode} msg=${failure.message}');
    throw failure;
  }

  /// Poll the latest job completion status for a post.
  static Future<JobCompletionStatus?> getJobStatus(String postId) async {
    try {
      final response = await api
          .get(Uri.parse('${ApiConfig.baseUrl}/jobs/$postId/status'))
          .timeout(_timeout);

      if (response.statusCode == 200) {
        final body = response.body.trim();
        final json = (body == 'null' || body.isEmpty)
            ? null
            : jsonDecode(body) as Map<String, dynamic>?;
        final status = json == null ? null : JobCompletionStatus.fromJson(json);
        _statusMemo[postId] = status;
        return status;
      }
    } catch (e) {
      debugPrint('[JobsService] getJobStatus error: $e');
    }
    return null;
  }

  // ── Known job statuses ─────────────────────────────────────────────────
  //
  // A job screen used to open without its completion status and then insert
  // the status card and change its bottom bar when the answer came ("Mark
  // Job Done" turning into something else). Answers are kept here, warmed by
  // My posts for the viewer's own jobs, and read on the screen's first frame.
  // "No status yet" is an answer too (a stored null); a failed read is not.

  static final Map<String, JobCompletionStatus?> _statusMemo = {};

  /// Whether the server has answered for [postId] this session.
  static bool hasKnownJobStatus(String postId) => _statusMemo.containsKey(postId);

  /// That answer (null = no completion yet). Check [hasKnownJobStatus] first.
  static JobCompletionStatus? knownJobStatus(String postId) => _statusMemo[postId];

  /// Asks, in the background, for every job in [posts] that has a provider
  /// and is not known yet.
  static void warmJobStatuses(Iterable<PostModel> posts) {
    for (final p in posts) {
      if ((p.selectedProviderUserId ?? '').isEmpty) continue;
      if (p.status != 'assigned' && p.status != 'completed' && p.status != 'disputed') continue;
      if (hasKnownJobStatus(p.id)) continue;
      unawaited(getJobStatus(p.id));
    }
  }

  /// Archive (soft delete) a post via the backend. The server enforces the
  /// deletion policy (blocked while funds are in escrow or a dispute is active)
  /// and never hard-deletes. Throws [JobsException] with a user-facing message
  /// when archiving is not allowed.
  static Future<void> archivePost({
    required String postId,
    required String userId,
  }) async {
    final response = await api
        .post(
          Uri.parse('${ApiConfig.baseUrl}/jobs/$postId/archive'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'user_id': userId}),
        )
        .timeout(_timeout);

    if (response.statusCode == 200 || response.statusCode == 201) return;
    throw _failure(response);
  }

  /// Participant-scoped job lifecycle aggregate (payment + completion + dispute +
  /// timeline) — the single source of truth for the Job Lifecycle Detail screen.
  static Future<JobLifecycle> getLifecycle({
    required String postId,
    required String userId,
  }) async =>
      JobLifecycle.fromJson(await getLifecycleJson(postId: postId, userId: userId));

  /// The lifecycle exactly as the server sent it. The chat database keeps it
  /// (`ChatStore.saveJobSnapshot`) so the pinned job bar can be drawn offline,
  /// and `JobLifecycle.fromJson` reads it back unchanged.
  static Future<Map<String, dynamic>> getLifecycleJson({
    required String postId,
    required String userId,
  }) async {
    final uri = Uri.parse(
      '${ApiConfig.baseUrl}/jobs/$postId/lifecycle?user_id=${Uri.encodeComponent(userId)}',
    );
    final response = await api.get(uri).timeout(_timeout);

    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw _failure(response);
  }

  /// The [JobsException] for a non-2xx [response], ALWAYS carrying its status.
  ///
  /// Every failure path used to `jsonDecode` the body first. A hosting proxy's
  /// 502/503 is an HTML page, not JSON, so that decode threw a FormatException
  /// with no status attached — and "Help24 is temporarily unavailable" arrived
  /// at the screen as an unclassifiable error ("Unexpected character").
  static JobsException _failure(http.Response response) {
    var message = 'Something went wrong. Please try again.';
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) message = _extractMessage(decoded);
    } catch (_) {
      // Not JSON. The status code carries the meaning.
    }
    return JobsException(message, statusCode: response.statusCode);
  }

  static String _extractMessage(Map<String, dynamic> json) {
    final msg = json['message'];
    if (msg is List) return (msg as List<dynamic>).join('; ');
    if (msg is String) return msg;
    return 'Something went wrong. Please try again.';
  }
}
