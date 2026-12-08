import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

// Backend calls go through the authenticated client: it attaches the Firebase
// ID token the server binds identity from. The http alias is still imported
// for its response types. See api_client.dart.
import 'api_client.dart';
import '../config/api_config.dart';
import '../models/post_model.dart';
import '../utils/phone_utils.dart';

class MpesaException implements Exception {
  final String message;
  final int? statusCode;
  MpesaException(this.message, {this.statusCode});
  @override
  String toString() => 'MpesaException: $message';
}

class PaymentInitResult {
  final String message;
  final String transactionId;
  final String checkoutRequestId;

  const PaymentInitResult({
    required this.message,
    required this.transactionId,
    required this.checkoutRequestId,
  });

  factory PaymentInitResult.fromJson(Map<String, dynamic> json) {
    return PaymentInitResult(
      message: json['message'] as String? ?? '',
      transactionId: json['transaction_id'] as String? ?? '',
      checkoutRequestId: json['checkout_request_id'] as String? ?? '',
    );
  }
}

class PaymentStatusResult {
  final String status;
  final String? mpesaReceipt;
  final String? failureReason;
  /// Escrow holding status (locked | payout_pending | released | refunded), from
  /// the backend's joined escrow row. Lets clients read settlement state WITHOUT
  /// touching the RLS-locked escrow table directly (security: S2 lockdown).
  final String? escrowStatus;

  const PaymentStatusResult({
    required this.status,
    this.mpesaReceipt,
    this.failureReason,
    this.escrowStatus,
  });

  factory PaymentStatusResult.fromJson(Map<String, dynamic> json) {
    // PostgREST may return the embedded escrow as an object (to-one) or a
    // single-element array (to-many) depending on the detected relationship.
    final raw = json['escrow'];
    Map<String, dynamic>? escrow;
    if (raw is Map<String, dynamic>) {
      escrow = raw;
    } else if (raw is List && raw.isNotEmpty && raw.first is Map<String, dynamic>) {
      escrow = raw.first as Map<String, dynamic>;
    }
    return PaymentStatusResult(
      status: json['status'] as String? ?? 'unknown',
      mpesaReceipt: json['mpesa_receipt'] as String?,
      failureReason: json['failure_reason'] as String?,
      escrowStatus: escrow?['status'] as String?,
    );
  }

  bool get isPending => status == 'pending';
  bool get isPaid => status == 'paid';
  bool get isFailed => status == 'failed';
}

class MpesaService {
  static const Duration _timeout = Duration(seconds: 30);

  /// Initiate STK push.
  ///
  /// [buyerPhone] is validated client-side for early UX feedback but NOT sent
  /// to the backend — the server fetches the buyer's phone from the DB using
  /// [buyerUserId].
  static Future<PaymentInitResult> initiatePayment({
    required String postId,
    required String buyerUserId,
    required String buyerPhone,
    bool materialsAdvance = false,
    int? expectedTotal,
  }) async {
    final normalized = normalizeKenyanNumber(buyerPhone);
    if (normalized == null) {
      throw MpesaException(
        'Invalid M-Pesa number "$buyerPhone". Update your profile with a valid 254XXXXXXXXX number.',
      );
    }

    final body = {
      'post_id': postId,
      'buyer_user_id': buyerUserId,
      // Sent only when chosen, so the request is byte-for-byte what it was otherwise.
      if (materialsAdvance) 'materials_advance': true,
      // The total the screen showed. The server refuses, before any prompt,
      // if it would charge anything else.
      if (expectedTotal != null) 'expected_total': expectedTotal,
    };

    debugPrint('[MpesaService] POST ${ApiConfig.initiatePayment} post=$postId buyer=$buyerUserId');

    final http.Response response;
    try {
      response = await api
          .post(
            Uri.parse(ApiConfig.initiatePayment),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(_timeout);
    } catch (e) {
      // Rethrown as-is: the caller maps it, and only the original exception
      // tells "offline" from "timed out" — a timeout here means the prompt may
      // still arrive, which the payer needs to be told.
      debugPrint('[PAYMENT][MpesaService] network error: $e');
      rethrow;
    }

    debugPrint('[MpesaService] status=${response.statusCode} body=${response.body}');

    if (response.statusCode == 200 || response.statusCode == 201) {
      return PaymentInitResult.fromJson(
          jsonDecode(response.body) as Map<String, dynamic>);
    }

    final errorMessage = _extractErrorMessage(response.statusCode, response.body);
    debugPrint('[MpesaService] error extracted: $errorMessage');
    throw MpesaException(errorMessage, statusCode: response.statusCode);
  }

  /// Extracts a user-friendly error string from a non-2xx backend response.
  /// Handles NestJS exception bodies, class-validator arrays, and raw text.
  static String _extractErrorMessage(int statusCode, String body) {
    debugPrint('[MpesaService] _extractErrorMessage status=$statusCode body=$body');
    try {
      final json = jsonDecode(body) as Map<String, dynamic>;
      final msg = json['message'];

      // class-validator returns an array of field-level messages.
      // Map them to a single readable string — hide internal field names.
      if (msg is List && msg.isNotEmpty) {
        final joined = msg.join(' | ');
        debugPrint('[MpesaService] class-validator array: $joined');
        // If any entry mentions phone, surface a clean message.
        final lower = joined.toLowerCase();
        if (lower.contains('phone') || lower.contains('buyer_phone')) {
          return 'Please add a valid M-Pesa number (254XXXXXXXXX) to your profile.';
        }
        return 'Unable to start payment. Check your details and try again.';
      }

      // Plain string message from BadRequestException / custom throw. Carried
      // for MpesaFailureCopy to READ; it is never shown as written.
      if (msg is String && msg.isNotEmpty) return msg;
    } catch (_) {
      // Body wasn't JSON — a proxy's "Bad Gateway" or an HTML error page.
      // Never forwarded: the status fallback below says it in our words.
    }

    // Fallback by status code.
    if (statusCode == 401 || statusCode == 403) return 'Please log in to continue.';
    if (statusCode == 404) return 'Service not found. It may have been removed.';
    if (statusCode == 409) return 'Payment has already been made for this service.';
    debugPrint('[MpesaService] start-payment failed status=$statusCode body=$body');
    if (statusCode >= 500) {
      return "We're having trouble reaching M-Pesa. Please try again shortly.";
    }
    return 'Payment could not be started. Please try again.';
  }

  /// Sandbox smoke-test — calls /mpesa/test-stk with the supplied [phone].
  /// Amount is fixed at 1 on the backend. Returns the raw response map.
  static Future<Map<String, dynamic>> testStk(String phone, {double amount = 1}) async {
    const url = '${ApiConfig.baseUrl}/mpesa/test-stk';
    debugPrint('[MpesaService] POST $url phone=$phone amount=$amount');
    try {
      final response = await api
          .post(
            Uri.parse(url),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'phone': phone, 'amount': amount}),
          )
          .timeout(_timeout);
      debugPrint('[MpesaService] test-stk status=${response.statusCode} body=${response.body}');
      return jsonDecode(response.body) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
  }

  /// DEV/sandbox only — forces the pending transaction for [postId] to "paid".
  /// The backend blocks this in production (returns 400).
  static Future<Map<String, dynamic>> forceSuccess(String postId) async {
    const url = '${ApiConfig.baseUrl}/mpesa/dev/force-success';
    debugPrint('[MpesaService][DEV] POST $url postId=$postId');
    try {
      final response = await api
          .post(
            Uri.parse(url),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'post_id': postId}),
          )
          .timeout(_timeout);
      debugPrint('[MpesaService][DEV] force-success ${response.statusCode} ${response.body}');
      return jsonDecode(response.body) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
  }

  /// Poll payment status by post ID. Keep polling while status is "pending".
  static Future<PaymentStatusResult> pollPaymentStatus(String postId) async {
    final url = '${ApiConfig.paymentStatus}/$postId';
    debugPrint('[MpesaService] GET $url');

    final http.Response response;
    try {
      response = await api.get(Uri.parse(url)).timeout(_timeout);
    } catch (e) {
      debugPrint('[MpesaService] poll network error: $e');
      throw MpesaException('Network error. Check your connection');
    }

    debugPrint('[MpesaService] poll ${response.statusCode}');

    if (response.statusCode == 200) {
      return PaymentStatusResult.fromJson(
          jsonDecode(response.body) as Map<String, dynamic>);
    }

    throw MpesaException('Could not fetch payment status',
        statusCode: response.statusCode);
  }

  // ── Whether a job is already paid for ───────────────────────────────────
  //
  // The job screen's pay button used to open as a spinner and then become
  // "Secure Service" or "Payment Secured". Answers are kept here, warmed by
  // My posts for the viewer's assigned jobs, and read on the first frame.

  /// A transaction in any post-payment state means the job is paid for.
  static const Set<String> securedStatuses = {
    'paid', 'payout_pending', 'released', 'disputed', 'refunded',
  };

  static final Map<String, bool> _securedMemo = {};

  /// The last answer for [postId] this session, or null if none yet.
  static bool? knownSecured(String postId) => _securedMemo[postId];

  /// Asks whether [postId] is paid for, remembers a definite answer (a
  /// status, or 404 = no payment yet), and returns it. Any other failure
  /// answers false, as the button always did, without remembering it.
  static Future<bool> checkSecured(String postId) async {
    try {
      final status = await pollPaymentStatus(postId);
      return _securedMemo[postId] = securedStatuses.contains(status.status);
    } on MpesaException catch (e) {
      if (e.statusCode == 404) _securedMemo[postId] = false;
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Asks, in the background, about each assigned paid-for-later job in
  /// [posts] that is not known yet.
  static void warmSecured(Iterable<PostModel> posts) {
    for (final p in posts) {
      if (p.status != 'assigned' || p.price <= 0) continue;
      if ((p.selectedProviderUserId ?? '').isEmpty) continue;
      if (_securedMemo.containsKey(p.id)) continue;
      unawaited(checkSecured(p.id));
    }
  }

  /// What paying for this job costs, exactly as the server will charge it.
  /// Throws [MpesaException] when it cannot be known: the payment screen then
  /// says so and offers a retry, rather than showing a total of its own that
  /// the M-Pesa prompt might contradict.
  static Future<PaymentQuote> fetchQuote({
    required String postId,
    required String userId,
  }) async {
    final http.Response response;
    try {
      final uri = Uri.parse('${ApiConfig.paymentQuote}/$postId')
          .replace(queryParameters: {'user_id': userId});
      response = await api.get(uri).timeout(_timeout);
    } catch (e) {
      debugPrint('[MpesaService] quote network error: $e');
      rethrow;
    }
    if (response.statusCode == 200) {
      return PaymentQuote.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    throw MpesaException(_extractErrorMessage(response.statusCode, response.body),
        statusCode: response.statusCode);
  }

  /// Can this job be paid with Materials Advance? Null when it cannot be
  /// known (offline, an older backend, any error): the payment screen then
  /// simply does not offer it, and paying the normal way is unaffected.
  static Future<MaterialsAdvanceQuote?> fetchMaterialsAdvanceQuote({
    required String postId,
    required String userId,
  }) async {
    try {
      final uri = Uri.parse('${ApiConfig.materialsAdvance}/$postId')
          .replace(queryParameters: {'user_id': userId});
      final response = await api.get(uri).timeout(_timeout);
      if (response.statusCode != 200) return null;
      return MaterialsAdvanceQuote.fromJson(
          jsonDecode(response.body) as Map<String, dynamic>);
    } catch (e) {
      debugPrint('[MpesaService] materials advance quote unavailable: $e');
      return null;
    }
  }

  /// The customer's "Send materials money". Returns the server's message;
  /// throws [MpesaException] with a readable message when it is refused.
  static Future<String> releaseMaterialsAdvance({
    required String postId,
    required String userId,
  }) async {
    final http.Response response;
    try {
      response = await api
          .post(
            Uri.parse('${ApiConfig.materialsAdvance}/$postId/release'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'user_id': userId}),
          )
          .timeout(_timeout);
    } catch (e) {
      debugPrint('[MpesaService] materials advance release network error: $e');
      throw MpesaException(
          'Could not reach Help24. Nothing was sent; check your connection and try again.');
    }
    if (response.statusCode == 200 || response.statusCode == 201) {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      return json['message'] as String? ?? 'The materials money is on its way.';
    }
    throw MpesaException(_extractErrorMessage(response.statusCode, response.body),
        statusCode: response.statusCode);
  }
}

/// GET /mpesa/quote/:postId: the job, the fee, the total, and why the fee is
/// what it is. The one source of the numbers on the payment screen.
class PaymentQuote {
  final int jobAmount;
  final int fee;
  final int total;

  /// True when the fee is a repeat job's lower fee, not the normal 5%.
  final bool isRepeat;

  /// The normal 5% fee for this job, so a repeat can say what it saves. Null
  /// from a backend before 2026-12-07; the screen then works it out.
  final int? standardFee;

  /// Hire again: the provider has not accepted, so nothing can be paid yet.
  final bool awaitingProvider;

  const PaymentQuote({
    required this.jobAmount,
    required this.fee,
    required this.total,
    required this.isRepeat,
    required this.awaitingProvider,
    this.standardFee,
  });

  factory PaymentQuote.fromJson(Map<String, dynamic> json) {
    int n(String k) => (json[k] as num?)?.round() ?? 0;
    return PaymentQuote(
      jobAmount: n('job_amount'),
      fee: n('fee'),
      total: n('total'),
      isRepeat: json['fee_basis'] == 'repeat',
      awaitingProvider: json['awaiting_provider'] == true,
      standardFee: (json['standard_fee'] as num?)?.round(),
    );
  }
}

/// GET /mpesa/materials-advance/:postId: whether the job qualifies and what
/// the advance would be. The total is the same as paying normally.
class MaterialsAdvanceQuote {
  final bool available;
  final int jobAmount;
  final int advanceAmount;
  final int percent;
  final int minJobAmount;

  const MaterialsAdvanceQuote({
    required this.available,
    required this.jobAmount,
    required this.advanceAmount,
    required this.percent,
    required this.minJobAmount,
  });

  factory MaterialsAdvanceQuote.fromJson(Map<String, dynamic> json) {
    int n(String k) => (json[k] as num?)?.round() ?? 0;
    return MaterialsAdvanceQuote(
      available: json['available'] == true && n('advance_amount') > 0,
      jobAmount: n('job_amount'),
      advanceAmount: n('advance_amount'),
      percent: n('percent'),
      minJobAmount: n('min_job_amount'),
    );
  }
}
