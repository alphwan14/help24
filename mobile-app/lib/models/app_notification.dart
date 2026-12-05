import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../utils/plain_copy.dart';

/// One notification, exactly as the `notifications` table stores it.
@immutable
class AppNotification {
  final String id;
  final String type;
  final String title;
  final String body;
  final Map<String, dynamic> data;
  final bool read;
  final DateTime createdAt;

  const AppNotification({
    required this.id,
    required this.type,
    required this.title,
    required this.body,
    required this.data,
    required this.read,
    required this.createdAt,
  });

  factory AppNotification.fromJson(Map<String, dynamic> json) {
    final rawData = json['data'];
    return AppNotification(
      id: json['id']?.toString() ?? '',
      type: json['type'] as String? ?? '',
      // Server-written copy: shown without em dashes (utils/plain_copy.dart).
      title: plainCopy(json['title'] as String? ?? ''),
      body: plainCopy(json['body'] as String? ?? ''),
      data: rawData is Map ? Map<String, dynamic>.from(rawData) : const {},
      read: json['read'] as bool? ?? false,
      createdAt: DateTime.tryParse(json['created_at']?.toString() ?? '')?.toLocal() ??
          DateTime.now(),
    );
  }

  /// Round-trips through the on-device cache. Deliberately the same key names
  /// as the table, so a cached row and a fetched row parse through the one
  /// [AppNotification.fromJson] and can never drift apart.
  Map<String, dynamic> toCacheMap() => {
        'id': id,
        'type': type,
        'title': title,
        'body': body,
        'data': data,
        'read': read,
        'created_at': createdAt.toUtc().toIso8601String(),
      };

  AppNotification copyWith({bool? read}) => AppNotification(
        id: id,
        type: type,
        title: title,
        body: body,
        data: data,
        read: read ?? this.read,
        createdAt: createdAt,
      );

  NotificationKind get kind => NotificationKind.of(type);

  /// The listing this notification is about, when it names one. Used for the
  /// subject line and as half of the grouping key.
  String? get postId => _string('post_id');
  /// The listing a request_match names. Its own key, not post_id: apps before
  /// 1.0.7 send any post_id they do not recognise to the job-lifecycle
  /// screen, which refuses everyone but the client and the hired provider.
  String? get listingId => _string('listing_id') ?? postId;
  String? get chatId => _string('chat_id');
  String? get disputeId => _string('dispute_id');
  String? get transactionId => _string('transaction_id');

  /// The other person, when the payload names one. `provider_applied` carries
  /// the applicant; nothing else currently carries an actor id, so this is
  /// null far more often than not — and every surface that reads it must
  /// render perfectly well without it.
  String? get actorUserId =>
      _string('applicant_user_id') ?? _string('provider_id') ?? _string('actor_user_id');

  String? _string(String key) {
    final value = data[key];
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  /// What a group of these is keyed on: same kind, same subject.
  ///
  /// Three applications on one job collapse into one row; three applications
  /// across three jobs stay three rows, because they need three different
  /// decisions from the user.
  String get groupKey => '$type::${listingId ?? disputeId ?? chatId ?? id}';
}

/// The sections of the notification centre.
///
/// These are the user's mental model of the marketplace, not the database's:
/// somebody scanning the register is asking "is there money involved", "is
/// somebody waiting on me", "has something gone wrong" — never "which service
/// emitted this".
enum NotificationCategory {
  applications('Applications'),
  jobs('Jobs'),
  payments('Payments'),
  disputes('Disputes'),
  reviews('Reviews'),
  provider('Provider'),
  messages('Messages'),
  promotions('Promotions'),
  /// The person's own standing with Help24: warnings, restrictions, hidden
  /// listings. Never who reported them, never an internal note.
  account('Account'),
  system('System'),
  support('Support');

  const NotificationCategory(this.label);

  final String label;
}

/// How much of the user's attention a notification has earned.
///
/// WHY THIS IS NOT JUST A SORT KEY
/// -------------------------------
/// On Help24 the range runs from "your badge changed" to "money you are owed is
/// in dispute". Treating those as equal — which a pure timeline does — means the
/// important one is one scroll away from being missed, and the cost of missing
/// it is somebody's livelihood rather than a lost like.
///
/// Priority earns [critical] and [high] items a place in a pinned block ABOVE
/// the timeline, and only while they are UNREAD. Once read they fall back into
/// chronological history, because a resolved dispute from last week must not
/// outrank this morning's application. That is what keeps the register both
/// urgent and honest: importance decides what surfaces, recency decides
/// everything else, and nothing re-sorts under the reader.
enum NotificationPriority {
  /// Money and disputes. Real funds have moved, or are at risk.
  critical,

  /// Somebody is waiting on this user to act.
  high,

  /// Worth knowing, no action required.
  normal,

  /// Bookkeeping. True, unremarkable, and near the bottom.
  low;

  /// Ascending sort weight — lower sorts first.
  int get weight => index;

  bool get isPinnable =>
      this == NotificationPriority.critical || this == NotificationPriority.high;
}

/// Everything the app knows about a notification type, in ONE place.
///
/// THE DUPLICATION THIS RETIRES
/// ----------------------------
/// The taxonomy used to live in three files that were maintained separately and
/// agreed in none: the backend's canonical `NotificationType` union (22 types),
/// the notification tile's icon `switch` (14), and the tap router's `switch`
/// (16). The arithmetic is the bug: seven types — `review_received`,
/// `job_cancelled` and all four `promotion_*` among them — rendered as an
/// anonymous grey bell AND did nothing at all when tapped. A user who was told
/// their campaign had been rejected could tap it forever.
///
/// Sectioning, ordering, the icon, the tone, the action label and the
/// destination are now all derived from here, so a type can no longer be
/// half-supported: adding one is a single entry, and forgetting to add one
/// degrades to [unknown], which still renders and still goes somewhere sensible.
@immutable
class NotificationKind {
  /// The wire value stored in `notifications.type`.
  final String type;
  final NotificationCategory category;
  final NotificationPriority priority;
  final IconData icon;

  /// Which of the four tones this reads in. Colour is resolved against the
  /// theme at build time rather than stored, so dark mode is not a second
  /// table to keep in sync.
  final NotificationTone tone;

  /// The label on the tile's action button, when there is a real next step.
  /// Null means the notification is informational — and an informational row
  /// showing a button is how an app teaches people that its buttons are
  /// decoration.
  final String? action;

  const NotificationKind._({
    required this.type,
    required this.category,
    required this.priority,
    required this.icon,
    required this.tone,
    this.action,
  });

  /// The fallback for a type this build has never heard of.
  ///
  /// A forward-compatibility guarantee, not a defensive habit: it is what makes
  /// it safe for the backend to add a notification type before the client that
  /// understands it has shipped. The row renders with its server-written title
  /// and body — which are already human — and taps through to whatever context
  /// its payload names.
  static const NotificationKind unknown = NotificationKind._(
    type: '',
    category: NotificationCategory.system,
    priority: NotificationPriority.normal,
    icon: AppIcons.notifications,
    tone: NotificationTone.neutral,
  );

  static NotificationKind of(String type) => _byType[type] ?? unknown;

  /// Every type this build understands. Ordered by category for reading.
  static const List<NotificationKind> all = [
    // ── Applications ────────────────────────────────────────────────────────
    NotificationKind._(
      type: 'provider_applied',
      category: NotificationCategory.applications,
      priority: NotificationPriority.high,
      icon: AppIcons.applicantNew,
      tone: NotificationTone.accent,
      action: 'Review applicants',
    ),
    NotificationKind._(
      type: 'application_withdrawn',
      category: NotificationCategory.applications,
      priority: NotificationPriority.normal,
      icon: AppIcons.applicantWithdrawn,
      tone: NotificationTone.neutral,
      action: 'View applicants',
    ),
    // Request rescue: Help24 told this provider about an open request that
    // matches their work. The next step is theirs — an offer.
    NotificationKind._(
      type: 'request_match',
      category: NotificationCategory.applications,
      priority: NotificationPriority.normal,
      icon: AppIcons.postRequest,
      tone: NotificationTone.accent,
      action: 'Send an offer',
    ),

    // ── Jobs ────────────────────────────────────────────────────────────────
    NotificationKind._(
      type: 'provider_selected',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.high,
      icon: AppIcons.provider,
      tone: NotificationTone.positive,
      action: 'Open job chat',
    ),
    NotificationKind._(
      type: 'completion_requested',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.high,
      icon: AppIcons.completionRequested,
      tone: NotificationTone.accent,
      action: 'Review the work',
    ),
    NotificationKind._(
      type: 'job_approved',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.normal,
      icon: AppIcons.approved,
      tone: NotificationTone.positive,
      action: 'View job',
    ),
    NotificationKind._(
      type: 'job_cancelled',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.high,
      icon: AppIcons.error,
      tone: NotificationTone.warning,
      action: 'View job',
    ),
    // Hire again: a past customer sent a job straight to this provider; the
    // provider answered. Each opens the job, where Accept/Decline or Pay is.
    NotificationKind._(
      type: 'hire_again_requested',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.high,
      icon: AppIcons.provider,
      tone: NotificationTone.accent,
      action: 'Accept or decline',
    ),
    NotificationKind._(
      type: 'hire_again_accepted',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.high,
      icon: AppIcons.provider,
      tone: NotificationTone.positive,
      action: 'Pay to start',
    ),
    NotificationKind._(
      type: 'hire_again_declined',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.normal,
      icon: AppIcons.provider,
      tone: NotificationTone.warning,
      action: 'View request',
    ),
    NotificationKind._(
      type: 'hire_again_withdrawn',
      category: NotificationCategory.jobs,
      priority: NotificationPriority.normal,
      icon: AppIcons.provider,
      tone: NotificationTone.warning,
      action: 'View request',
    ),

    // ── Payments ────────────────────────────────────────────────────────────
    // Every one of these is critical. Money has moved, or is about to.
    NotificationKind._(
      type: 'payment_secured',
      category: NotificationCategory.payments,
      priority: NotificationPriority.critical,
      icon: AppIcons.escrow,
      tone: NotificationTone.positive,
      action: 'View job',
    ),
    NotificationKind._(
      type: 'payout_released',
      category: NotificationCategory.payments,
      priority: NotificationPriority.critical,
      icon: AppIcons.earnings,
      tone: NotificationTone.positive,
      action: 'View payout',
    ),
    NotificationKind._(
      type: 'escrow_released',
      category: NotificationCategory.payments,
      priority: NotificationPriority.critical,
      icon: AppIcons.escrowReleased,
      tone: NotificationTone.positive,
      action: 'View job',
    ),

    // ── Disputes ────────────────────────────────────────────────────────────
    NotificationKind._(
      type: 'dispute_opened',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.critical,
      icon: AppIcons.report,
      tone: NotificationTone.critical,
      action: 'Open dispute',
    ),
    NotificationKind._(
      type: 'dispute_opened_confirm',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.critical,
      icon: AppIcons.report,
      tone: NotificationTone.critical,
      action: 'Open dispute',
    ),
    NotificationKind._(
      type: 'dispute_evidence_requested',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.critical,
      icon: AppIcons.evidenceRequested,
      tone: NotificationTone.critical,
      action: 'Upload evidence',
    ),
    NotificationKind._(
      type: 'dispute_evidence_uploaded',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.normal,
      icon: AppIcons.attachment,
      tone: NotificationTone.warning,
      action: 'Open thread',
    ),
    NotificationKind._(
      type: 'dispute_message',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.high,
      icon: AppIcons.chat,
      tone: NotificationTone.warning,
      action: 'Open thread',
    ),
    NotificationKind._(
      type: 'dispute_resolved_release',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.critical,
      icon: AppIcons.dispute,
      tone: NotificationTone.positive,
      action: 'View resolution',
    ),
    NotificationKind._(
      type: 'dispute_resolved_refund',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.critical,
      icon: AppIcons.dispute,
      tone: NotificationTone.warning,
      action: 'View resolution',
    ),
    NotificationKind._(
      type: 'dispute_resolved_partial',
      category: NotificationCategory.disputes,
      priority: NotificationPriority.critical,
      icon: AppIcons.dispute,
      tone: NotificationTone.warning,
      action: 'View resolution',
    ),

    // ── Reviews ─────────────────────────────────────────────────────────────
    NotificationKind._(
      type: 'review_requested',
      category: NotificationCategory.reviews,
      priority: NotificationPriority.high,
      icon: AppIcons.review,
      tone: NotificationTone.accent,
      action: 'Leave a review',
    ),
    NotificationKind._(
      type: 'review_received',
      category: NotificationCategory.reviews,
      priority: NotificationPriority.normal,
      icon: AppIcons.reviewFilled,
      tone: NotificationTone.positive,
      action: 'View review',
    ),

    // ── Provider ────────────────────────────────────────────────────────────
    // Provider vetting (migration 135): an ID, receipt or certificate was
    // accepted, or turned down with a reason to fix. Both open the
    // verification screen, which shows what is held and what is next.
    NotificationKind._(
      type: 'verification_approved',
      category: NotificationCategory.provider,
      priority: NotificationPriority.normal,
      icon: AppIcons.verifiedProvider,
      tone: NotificationTone.positive,
      action: 'View verification',
    ),
    NotificationKind._(
      type: 'verification_rejected',
      category: NotificationCategory.provider,
      priority: NotificationPriority.high,
      icon: AppIcons.warning,
      tone: NotificationTone.warning,
      action: 'Send again',
    ),
    NotificationKind._(
      type: 'badge_earned',
      category: NotificationCategory.provider,
      priority: NotificationPriority.low,
      icon: AppIcons.badge,
      tone: NotificationTone.neutral,
      action: 'View profile',
    ),
    NotificationKind._(
      type: 'profile_updated',
      category: NotificationCategory.provider,
      priority: NotificationPriority.low,
      icon: AppIcons.profileUpdated,
      tone: NotificationTone.neutral,
    ),

    // ── Messages ────────────────────────────────────────────────────────────
    // Present so the kind is total over the backend's type union. Chat is
    // surfaced in the Messages tab and is filtered out of the bell entirely —
    // two inboxes for one conversation is how unread counts start lying.
    NotificationKind._(
      type: 'chat_message',
      category: NotificationCategory.messages,
      priority: NotificationPriority.normal,
      icon: AppIcons.chat,
      tone: NotificationTone.accent,
      action: 'Open chat',
    ),

    // ── Promotions ──────────────────────────────────────────────────────────
    NotificationKind._(
      type: 'promotion_payment_received',
      category: NotificationCategory.promotions,
      priority: NotificationPriority.normal,
      icon: AppIcons.receipt,
      tone: NotificationTone.positive,
      action: 'View campaign',
    ),
    NotificationKind._(
      type: 'promotion_live',
      category: NotificationCategory.promotions,
      priority: NotificationPriority.normal,
      icon: AppIcons.promote,
      tone: NotificationTone.positive,
      action: 'View campaign',
    ),
    NotificationKind._(
      type: 'promotion_rejected',
      category: NotificationCategory.promotions,
      priority: NotificationPriority.high,
      icon: AppIcons.retired,
      tone: NotificationTone.warning,
      action: 'View campaign',
    ),
    NotificationKind._(
      type: 'promotion_completed',
      category: NotificationCategory.promotions,
      priority: NotificationPriority.low,
      icon: AppIcons.success,
      tone: NotificationTone.neutral,
      action: 'View campaign',
    ),

    // ── Account (Trust & Safety) ────────────────────────────────────────────
    // Every one routes to Account status, which reads the standing itself:
    // these rows carry no ids, and their text names no reporter.
    NotificationKind._(
      type: 'account_suspended',
      category: NotificationCategory.account,
      priority: NotificationPriority.critical,
      icon: AppIcons.securityAlert,
      tone: NotificationTone.critical,
      action: 'View details',
    ),
    NotificationKind._(
      type: 'account_banned',
      category: NotificationCategory.account,
      priority: NotificationPriority.critical,
      icon: AppIcons.securityAlert,
      tone: NotificationTone.critical,
      action: 'View details',
    ),
    NotificationKind._(
      type: 'account_restricted',
      category: NotificationCategory.account,
      priority: NotificationPriority.high,
      icon: AppIcons.securityAlert,
      tone: NotificationTone.warning,
      action: 'View details',
    ),
    NotificationKind._(
      type: 'account_warning',
      category: NotificationCategory.account,
      priority: NotificationPriority.high,
      icon: AppIcons.warning,
      tone: NotificationTone.warning,
      action: 'Read warning',
    ),
    NotificationKind._(
      type: 'content_removed',
      category: NotificationCategory.account,
      priority: NotificationPriority.high,
      icon: AppIcons.warning,
      tone: NotificationTone.warning,
      action: 'Get help',
    ),
    NotificationKind._(
      type: 'account_restored',
      category: NotificationCategory.account,
      priority: NotificationPriority.normal,
      icon: AppIcons.success,
      tone: NotificationTone.positive,
    ),

    // ── System / Support ────────────────────────────────────────────────────
    // A receipt for a report the person filed. Informational by design: the
    // outcome of a report is never shown to the person who made it.
    NotificationKind._(
      type: 'report_received',
      category: NotificationCategory.support,
      priority: NotificationPriority.low,
      icon: AppIcons.report,
      tone: NotificationTone.neutral,
    ),
    NotificationKind._(
      type: 'security_alert',
      category: NotificationCategory.system,
      priority: NotificationPriority.critical,
      icon: AppIcons.securityAlert,
      tone: NotificationTone.critical,
    ),
    NotificationKind._(
      type: 'maintenance',
      category: NotificationCategory.system,
      priority: NotificationPriority.low,
      icon: AppIcons.maintenance,
      tone: NotificationTone.neutral,
    ),
    NotificationKind._(
      type: 'version_update',
      category: NotificationCategory.system,
      priority: NotificationPriority.low,
      icon: AppIcons.appUpdate,
      tone: NotificationTone.neutral,
    ),
    NotificationKind._(
      type: 'support_reply',
      category: NotificationCategory.support,
      priority: NotificationPriority.high,
      icon: AppIcons.support,
      tone: NotificationTone.accent,
      // Opens Message Help24: one ongoing conversation, not a ticket.
      action: 'Open conversation',
    ),
    NotificationKind._(
      type: 'support_ticket_updated',
      category: NotificationCategory.support,
      priority: NotificationPriority.normal,
      icon: AppIcons.supportTicket,
      tone: NotificationTone.neutral,
      action: 'Open ticket',
    ),
  ];

  static final Map<String, NotificationKind> _byType = {
    for (final kind in all) kind.type: kind,
  };
}

/// The four tones a notification can read in. Resolved against the theme so
/// there is one colour decision per tone rather than one per type per mode.
enum NotificationTone {
  /// Money arrived, work was approved, a dispute went your way.
  positive,

  /// Something needs doing, or is happening now.
  accent,

  /// Something went against the user but is not an emergency.
  warning,

  /// A dispute, or a security event. The loudest the register gets.
  critical,

  /// True and unremarkable.
  neutral;

  Color color(bool isDark) => switch (this) {
        NotificationTone.positive => AppTheme.successGreen,
        NotificationTone.accent => AppTheme.primaryAccent,
        NotificationTone.warning => AppTheme.warningOrange,
        NotificationTone.critical => AppTheme.errorRed,
        NotificationTone.neutral =>
          isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
      };
}
