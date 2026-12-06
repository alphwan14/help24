import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../models/post_model.dart';
import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/avatar_images.dart';
import '../utils/photo_urls.dart';

/// Spacing constants for card layout (8–12px system).
const double kCardPadding = 12;
const double kCardGap = 8;
const double kCardRadius = 12;

/// The button an author sees on their OWN listing, on every feed surface.
///
/// Lives here — not inside one card — because Discover (`PostCard`) and the
/// Jobs tab (`JobCard`) render the same listing. `JobCard` used to draw a plain
/// "Apply" regardless of ownership, so the same job invited its author to apply
/// on one tab and offered management on another. One widget, one answer.
///
/// It never says "Apply". It opens management: applicants while the listing is
/// open, job status once it has progressed.
class OwnerCta extends StatelessWidget {
  final PostType type;

  /// Lifecycle state: open | assigned | completed | disputed | cancelled.
  final String status;

  /// Number of applications received — folded into the label so the author can
  /// see there is something waiting without opening anything.
  final int applicationCount;

  /// True when the job is 'completed' but the payout has not settled yet.
  final bool payoutInProgress;

  final VoidCallback? onTap;

  const OwnerCta({
    super.key,
    required this.type,
    required this.status,
    this.applicationCount = 0,
    this.payoutInProgress = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);

    if (type == PostType.offer) {
      return _button(
        icon: AppIcons.listing,
        label: 'My Offer',
        color: null,
      );
    }

    // Requests and job posts — label and colour driven by lifecycle status.
    switch (status) {
      case 'assigned':
        return _button(
          icon: AppIcons.jobInProgress,
          label: 'In Progress',
          color: c.contentPrimary,
        );
      case 'completed':
        return _button(
          icon: payoutInProgress
              ? AppIcons.pending
              : AppIcons.success,
          label: payoutInProgress ? 'Finalizing' : 'Completed',
          color: payoutInProgress ? c.cautionText : c.positiveText,
        );
      case 'disputed':
        return _button(
          icon: AppIcons.report,
          label: 'Disputed',
          color: c.criticalText,
        );
      case 'cancelled':
        return _button(
          icon: AppIcons.retired,
          label: 'Closed',
          color: c.contentTertiary,
        );
      default: // 'open'
        final hasApps = applicationCount > 0;
        return _button(
          icon: hasApps ? AppIcons.applicantsActive : AppIcons.applicants,
          label: hasApps ? 'Applications ($applicationCount)' : 'Manage',
          color: hasApps ? c.contentPrimary : c.contentSecondary,
        );
    }
  }

  /// Outlined on purpose: "this is mine" must not look like "do something".
  ///
  /// ── Two corrections, both made after seeing it on a device ────────────
  /// It inherited `OutlinedButtonThemeData`, which the token layer gave a
  /// 48 px minimum and 24 px side padding so that a STANDALONE secondary
  /// action meets the touch-target floor. Inside a feed card that produced a
  /// slab tall enough to wrap "Applications (2)" onto two lines. It states its
  /// own size now.
  ///
  /// And it no longer takes the accent. The label already says whose listing
  /// this is; colouring it as well made the owner's card the loudest thing in
  /// a feed of other people's work — which is the opposite of what an
  /// "outlined on purpose" button is for. Colour is kept only where it carries
  /// a STATE the owner has to act on (disputed, finalizing).
  Widget _button({required IconData icon, required String label, required Color? color}) {
    return OutlinedButton.icon(
      onPressed: onTap,
      icon: Icon(icon, size: 14),
      label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
        minimumSize: const Size(0, 40),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        foregroundColor: color,
        textStyle: AppTypeScale.label.copyWith(
          fontFamily: AppTypeScale.family,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// Circular avatar with optional image URL; uses placeholder if empty.
class MarketplaceAvatar extends StatelessWidget {
  final String? imageUrl;
  final String displayName;
  final double size;

  const MarketplaceAvatar({
    super.key,
    this.imageUrl,
    required this.displayName,
    this.size = 40,
  });

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final placeholderColor = c.surfaceSunken;
    final initialsColor = c.contentSecondary;

    if (imageUrl != null && imageUrl!.isNotEmpty) {
      return ClipOval(
        child: SizedBox(
          width: size,
          height: size,
          // Never a visible load: zero fade so warmed/disk-cached avatars
          // paint the same frame as the card; the rare cold fetch sits on the
          // initials placeholder — no spinner.
          // The shared small-avatar decode (utils/avatar_images.dart): the
          // entry AppProvider warms, and the one the job screen paints.
          child: CachedNetworkImage(
            imageUrl: displayPhotoUrl(imageUrl!),
            fit: BoxFit.cover,
            memCacheWidth: avatarDecodeWidth(context, size),
            fadeInDuration: Duration.zero,
            fadeOutDuration: Duration.zero,
            placeholderFadeInDuration: Duration.zero,
            placeholder: (_, __) => _placeholder(placeholderColor, initialsColor),
            errorWidget: (_, __, ___) =>
                _brokenImagePlaceholder(placeholderColor, initialsColor),
          ),
        ),
      );
    }

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: placeholderColor,
        shape: BoxShape.circle,
      ),
      child: Center(
        child: Text(
          displayName.isNotEmpty ? displayName.substring(0, 1).toUpperCase() : '?',
          style: TextStyle(
            color: initialsColor,
            fontSize: size * 0.4,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  // These two used to hard-code `AppTheme.darkTextTertiary` for the glyph in
  // BOTH themes, so a cold avatar in light mode drew a dark-theme grey on a
  // light surface. The colours are passed in from the resolved palette now.
  Widget _placeholder(Color bg, Color fg) {
    return Container(
      color: bg,
      child: Center(
        child: Text(
          displayName.isNotEmpty ? displayName.substring(0, 1).toUpperCase() : '?',
          style: TextStyle(
            color: fg,
            fontSize: size * 0.4,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// When image URL exists but load fails: show icon, not initials (per spec).
  Widget _brokenImagePlaceholder(Color bg, Color fg) {
    return Container(
      color: bg,
      child: Center(
        child: Icon(
          AppIcons.person,
          size: size * 0.5,
          color: fg,
        ),
      ),
    );
  }

}

/// Urgency indicator: dot + label. No glow, no blinking.
class UrgencyChip extends StatelessWidget {
  final Urgency urgency;

  const UrgencyChip({super.key, required this.urgency});

  @override
  Widget build(BuildContext context) {
    final (color, label) = _style;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: AppRadius.pillAll,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  // THE THIRD COPY OF THE URGENCY PALETTE, now deleted.
  //
  // E53935 / FF9800 / 4CAF50 lived here, in PostModel.urgencyColor AND in
  // JobModel.urgencyColor — three hand-maintained copies of one idea, none of
  // which matched AppTheme's error / warning / success. That is how a card
  // came to show a "Soon" tag in FF9800 beside a "Payment Protected" tag in
  // F59E0B: two ambers, two pixels apart, on one card.
  (Color, String) get _style => switch (urgency) {
        Urgency.urgent => (AppTheme.errorRed, 'Urgent'),
        Urgency.soon => (AppTheme.warningOrange, 'Soon'),
        Urgency.flexible => (AppTheme.successGreen, 'Flexible'),
      };
}

/// Location chip: "📍 City" (Kenyan cities).
class LocationChip extends StatelessWidget {
  final String location;

  const LocationChip({super.key, required this.location});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fg = isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;
    final bg = isDark
        ? AppTheme.darkTextTertiary.withValues(alpha: 0.15)
        : AppTheme.lightTextTertiary.withValues(alpha: 0.15);

    // Normalize: use first part if "Area, City", else use as-is for city name
    final display = location.contains(',')
        ? location.split(',').last.trim()
        : location.trim();
    final text = display.isEmpty ? 'Kenya' : display;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: AppRadius.pillAll,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.location, size: 14, color: fg),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              color: fg,
              fontSize: 11,
              fontWeight: FontWeight.w500,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}
