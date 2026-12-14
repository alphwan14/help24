import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/attribute_display.dart';
import '../models/post_model.dart';
import '../providers/app_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/connectivity_provider.dart';
import '../services/application_service.dart';
import '../services/category_schema_service.dart';
import '../services/hire_again_cache.dart';
import '../services/hire_again_service.dart';
import '../services/jobs_service.dart';
import '../services/mpesa_service.dart';
import '../services/post_service.dart';
import '../services/reputation_service.dart';
import '../services/saved_service.dart';
import '../services/user_profile_service.dart';
import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/action_feedback.dart';
import '../utils/error_mapper.dart';
import '../utils/avatar_images.dart';
import '../utils/one_at_a_time.dart';
import '../utils/payment_copy.dart';
import '../utils/phone_utils.dart';
import '../utils/post_ownership.dart';
import '../utils/time_utils.dart';
import '../widgets/applicant_card.dart';
import '../widgets/auth_guard.dart';
import '../widgets/hire_again_bar.dart';
import '../widgets/loading_empty_offline.dart' show SkeletonPulse;
import '../widgets/post_flows.dart';
import '../widgets/reputation_widgets.dart';
import '../widgets/zoomable_image.dart';
import 'applications_screen.dart';
import 'approve_or_dispute_screen.dart';
import 'hire_again_screen.dart';
import 'job_lifecycle_screen.dart';
import 'mark_complete_screen.dart';
import 'payment_screen.dart';
import '../models/moderation.dart';
import '../widgets/report_sheet.dart';
import '../utils/vetting_labels.dart';
import '../widgets/vetting_badge.dart';
import '../widgets/vetting_gate.dart';
import '../utils/photo_urls.dart';
import '../utils/post_photos.dart';

/// Production post detail, the conversion surface of Help24.
///
/// Replaces the old 85%-height discover bottom sheet AND the simplified
/// `_PostDetailPage` that chat used, so there is exactly ONE detail
/// implementation. Layout: media header → identity (type/urgency/time) →
/// title → price → author trust card → description → structured details →
/// payment protection → role-specific management (applicants / job status),
/// with a sticky bottom action bar carrying the single most relevant action
/// for the viewer's role and the post's state.
///
/// All business rules are inherited unchanged from the old sheet:
/// duplicate-apply guard, M-Pesa prechecks, payment-secured lock, provider
/// selection, job lifecycle actions, archive-on-delete.
///
/// THE CANONICAL OWNER SURFACE. Every entry point that opens a listing, the
/// Discover feed, the Jobs tab, Profile → My Posts, Saved, a chat's post
/// banner, lands here, so the author gets the same management experience
/// regardless of where they came from. Its owner affordances are gated on
/// [listingTakesApplications], NOT on `type == PostType.request`: that
/// mis-gate is what left a job author with a dead sentence ("You posted this
/// job") and no route to their applicants.
class PostDetailScreen extends StatefulWidget {
  final PostModel post;

  const PostDetailScreen({super.key, required this.post});

  @override
  State<PostDetailScreen> createState() => _PostDetailScreenState();
}

class _PostDetailScreenState extends State<PostDetailScreen> {
  /// Local selection override, updated immediately after "Select" so the
  /// payment button appears without waiting for a feed reload.
  String? _selectedProviderId;

  /// WHETHER THE VIEWER HAS APPLIED IS KNOWN BEFORE THE SCREEN OPENS.
  ///
  /// The answer comes from AppProvider's applied set (loaded at sign-in, kept
  /// on disk per account, updated the moment an apply succeeds), the same set
  /// the feed cards read. This screen used to start at "not applied" and ask
  /// the server after it opened, so every applied post showed "Offer Service"
  /// for a round trip and then flipped to "You already applied". Reported
  /// from the device as the server being slow; it was the order of events.
  ///
  /// The per-screen check below still runs, as a backstop for an apply made
  /// on another device since the set was loaded. It can only add to the set.
  /// [_appliedResolved] lets the bar show its button when the set is not
  /// known yet (first launch after install, before the server answers) and
  /// this check has answered "no".
  bool _appliedChecked = false;
  bool _appliedResolved = false;

  /// Seeded from JobsService's known statuses (My posts warms them), so the
  /// status card and the bottom bar are right on the first frame.
  /// [_jobStatusKnown] is false only until the server has answered once; the
  /// selected provider's bar holds its space meanwhile instead of offering
  /// "Mark Job Done" that may turn into something else.
  JobCompletionStatus? _jobStatus;
  bool _jobStatusKnown = false;
  bool _jobStatusChecked = false;

  /// Bumped after returning from PaymentScreen so the payment button re-runs
  /// its status check (the old sheet closed itself before paying; this screen
  /// stays open, so it must refresh).
  int _paymentRefreshTick = 0;

  /// The server's copy after the author changed the listing here (its type),
  /// shown in place of the one this screen was opened with.
  PostModel? _edited;

  /// Hire again request (services/hire_again_service.dart): where it stands.
  /// Null until the server answers; the bottom bar holds its space meanwhile.
  HireAgainState? _hireState;
  bool _hireStateChecked = false;
  bool _hireStateFailed = false;

  /// A finished job, seen by its customer: can they hire this provider again?
  /// Read from [HireAgainCache] on the first frame (My posts warms it at
  /// startup), so the bar is drawn once, in its final shape. [_hireOptionsKnown]
  /// is false only while nothing has answered yet; the bar then holds its
  /// space empty rather than show "Payment Secured" that turns into "Hire again".
  HireAgainOptions? _hireOptions;
  bool _hireOptionsKnown = false;
  bool _hireOptionsChecked = false;

  PostModel get post => _edited ?? widget.post;

  @override
  void initState() {
    super.initState();
    _selectedProviderId = post.selectedProviderUserId;
    // A closed Hire again request says so in its own marker: the bar is
    // right on the first frame; the server's answer still follows.
    _hireState = hireAgainStateFromAttributes(post.attributes);
    if (JobsService.hasKnownJobStatus(post.id)) {
      _jobStatus = JobsService.knownJobStatus(post.id);
      _jobStatusKnown = true;
    }
  }

  // One-shot checks mirror the old sheet: they run from build the first time
  // their preconditions hold (auth may arrive after the screen opens).
  void _runOneShotChecks(String currentUserId, bool isAuthor) {
    // Job posts take applications too, checking only requests meant a user who
    // had already applied to a job was invited to apply again from here.
    if (!_appliedChecked &&
        !isAuthor &&
        currentUserId.isNotEmpty &&
        listingTakesApplications(post.type)) {
      _appliedChecked = true;
      final postId = post.id;
      ApplicationService.hasApplied(postId, currentUserId).then((applied) {
        if (!mounted) return;
        if (applied) context.read<AppProvider>().markApplied(postId);
        setState(() => _appliedResolved = true);
      });
    }
    if (!_jobStatusChecked &&
        post.type == PostType.request &&
        _selectedProviderId != null) {
      _jobStatusChecked = true;
      _refreshJobStatus();
    }
    if (!_hireStateChecked &&
        currentUserId.isNotEmpty &&
        isHireAgainPost(post.attributes) &&
        (isAuthor || _selectedProviderId == currentUserId)) {
      _hireStateChecked = true;
      _loadHireState(currentUserId);
    }
    final providerId = _selectedProviderId;
    if (!_hireOptionsChecked &&
        isAuthor &&
        currentUserId.isNotEmpty &&
        post.status == 'completed' &&
        providerId != null &&
        providerId.isNotEmpty) {
      _hireOptionsChecked = true;
      final cached = HireAgainCache.instance.peek(currentUserId, providerId);
      if (cached != null) {
        _hireOptions = cached;
        _hireOptionsKnown = true;
      }
      _loadHireOptions(currentUserId, providerId);
    }
  }

  /// The server's copy of this post, in place of the one the screen opened with.
  Future<void> _reloadPost() async {
    final fresh = await PostService.getPostById(post.id).catchError((Object _) => null);
    if (fresh != null && mounted) setState(() => _edited = fresh);
  }

  Future<void> _loadHireState(String uid) async {
    try {
      final state = await HireAgainService.stateOf(postId: post.id, userId: uid);
      if (!mounted) return;
      setState(() {
        _hireState = state;
        _hireStateFailed = false;
      });
    } catch (e) {
      debugPrint('[HireAgain] state failed post=${post.id}: $e');
      if (mounted) setState(() => _hireStateFailed = true);
    }
  }

  /// Offered only when the server says so; a failure keeps what is known
  /// (nothing, when nothing was), and the bar falls back to the paid state.
  Future<void> _loadHireOptions(String uid, String providerId) async {
    final options = await HireAgainCache.instance.fetch(uid, providerId);
    if (!mounted) return;
    setState(() {
      if (options != null) _hireOptions = options;
      _hireOptionsKnown = true;
    });
  }

  /// The bottom bar while a Hire again request has no yes yet, or after a
  /// no. Null once accepted (or for any other job): the normal bar applies.
  Widget? _hireAgainBar({
    required bool isAuthor,
    required bool isSelectedProvider,
    required String currentUserId,
  }) {
    if (!isHireAgainPost(post.attributes) || !(isAuthor || isSelectedProvider)) {
      return null;
    }
    final state = _hireState;
    if (state == HireAgainState.accepted) return null;
    final c = AppColors.of(context);
    if (state == null) {
      if (!_hireStateFailed) return const SizedBox(height: 52);
      return Row(
        children: [
          Expanded(
            child: Text("We couldn't load this request.",
                style: TextStyle(color: c.contentSecondary, fontSize: 13.5)),
          ),
          TextButton(
            onPressed: () {
              setState(() => _hireStateFailed = false);
              _loadHireState(currentUserId);
            },
            child: const Text('Try again'),
          ),
        ],
      );
    }
    if (state == HireAgainState.awaitingProvider) {
      return HireAgainBar(
        postId: post.id,
        currentUserId: currentUserId,
        viewerIsProvider: isSelectedProvider,
        price: post.price.round(),
        otherName: isSelectedProvider && post.authorName.trim().isNotEmpty
            ? post.authorName.trim()
            : null,
        onAnswered: (next) {
          setState(() {
            _hireState = next;
            // A no takes the provider off the job (it never counts against them).
            if (next != HireAgainState.accepted) _selectedProviderId = null;
          });
          if (next == HireAgainState.accepted) _refreshJobStatus();
          context.read<AppProvider>().loadPosts();
          // An accept can change the price (the provider's own): show the
          // server's copy, not the one this screen opened with (seen on the
          // S20+: Budget still read KES 2,500 after accepting at 2,800).
          _reloadPost();
        },
      );
    }
    return Text(
      state == HireAgainState.declined
          ? (isAuthor
              ? "They can't take this one. You can post it as a request so other providers can offer."
              : 'You declined this request.')
          : (isAuthor ? 'You withdrew this request.' : 'The customer withdrew this request.'),
      style: TextStyle(color: c.contentSecondary, fontSize: 13.5, height: 1.4),
    );
  }

  /// "Hire again" on a finished job: the same provider, a new job.
  Widget _hireAgainButton(HireAgainOptions options) {
    final name = options.lastJob?.providerName;
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton(
        onPressed: () {
          final providerId = _selectedProviderId!;
          openHireAgain(context, providerId: providerId, options: options).then((_) {
            // A request sent from there is now waiting: ask again, so this
            // button gives way instead of offering a second one (seen on the
            // S20+: the old job still said "Hire again" after sending).
            if (!mounted) return;
            final uid = context.read<AuthProvider>().currentUserId ?? '';
            if (uid.isEmpty) return;
            HireAgainCache.instance.forgetAll();
            setState(() {
              _hireOptions = null;
              _hireOptionsKnown = false;
            });
            _loadHireOptions(uid, providerId);
          });
        },
        child: Text(name == null ? 'Hire again' : 'Hire $name again'),
      ),
    );
  }

  /// Save/unsave, with the failure stated rather than implied.
  ///
  /// The service reverts its optimistic flip when the write is rejected, so
  /// the bookmark used to quietly un-fill itself and the user was left unsure
  /// whether the tap had registered at all.
  void _toggleSaved(BuildContext context, Future<bool> Function() toggle) {
    unawaited(() async {
      final ok = await toggle();
      if (!ok && context.mounted) {
        ActionFeedback.failure(context, null, context_: ErrorContext.save);
      }
    }());
  }

  void _refreshJobStatus() {
    JobsService.getJobStatus(post.id).then((s) {
      if (!mounted) return;
      setState(() {
        if (s != null) _jobStatus = s;
        _jobStatusKnown = true;
      });
    });
  }

  String get _aboutHeader => switch (post.type) {
        PostType.request => 'About this request',
        PostType.offer => 'About this service',
        PostType.job => 'About this job',
      };

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Consumer2<AuthProvider, ConnectivityProvider>(
      builder: (context, auth, connectivity, _) {
        final currentUserId = auth.currentUserId ?? '';
        // Shared rule, see utils/post_ownership.dart.
        final isAuthor = isListingOwner(
          authorUserId: post.authorUserId,
          viewerUserId: currentUserId,
        );
        final isOffline = connectivity.isOffline;

        final showPayButton = post.type == PostType.request &&
            isAuthor &&
            _selectedProviderId != null &&
            post.price > 0;

        final isSelectedProvider = post.type == PostType.request &&
            currentUserId.isNotEmpty &&
            _selectedProviderId != null &&
            _selectedProviderId == currentUserId &&
            !isAuthor;

        _runOneShotChecks(currentUserId, isAuthor);

        // Warm the shortlist ids so the bookmark renders its correct state.
        if (currentUserId.isNotEmpty) {
          SavedService.instance.ensureLoaded(currentUserId);
        }

        final bg = isDark ? AppTheme.darkBackground : AppTheme.lightBackground;

        return Scaffold(
          backgroundColor: bg,
          body: CustomScrollView(
            slivers: [
              _buildAppBar(context, isDark, isAuthor),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildIdentityRow(isDark),
                      const SizedBox(height: 14),
                      Text(
                        post.title,
                        style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                            ),
                      ),
                      const SizedBox(height: 10),
                      _buildCategoryRow(isDark),
                      if (isAuthor) _buildTypeSwitch(),
                      const SizedBox(height: AppSpace.xl),
                      _PriceBlock(post: post, isDark: isDark),
                      const SizedBox(height: AppSpace.xl),
                      _AuthorCard(
                        post: post,
                        isDark: isDark,
                        // Providers are savable from their service posts.
                        trailing: (post.type == PostType.offer &&
                                !isAuthor &&
                                post.authorUserId.isNotEmpty)
                            ? ListenableBuilder(
                                listenable: SavedService.instance,
                                builder: (context, _) {
                                  final saved = SavedService.instance
                                      .isProviderSaved(post.authorUserId);
                                  // A text action, not an outlined pill: the
                                  // card's one boxed thing is the card.
                                  return SizedBox(
                                    height: 36,
                                    child: TextButton.icon(
                                      onPressed: () {
                                        AuthGuard.requireAuth(
                                          context,
                                          action: 'save this provider',
                                          onAuthenticated: () =>
                                              _toggleSaved(
                                            context,
                                            () => SavedService.instance
                                                .toggleProvider(
                                              context
                                                      .read<AuthProvider>()
                                                      .currentUserId ??
                                                  '',
                                              post.authorUserId,
                                            ),
                                          ),
                                        );
                                      },
                                      icon: Icon(
                                        saved
                                            ? AppIcons.savedActive
                                            : AppIcons.saved,
                                        size: 15,
                                      ),
                                      label: Text(saved ? 'Saved' : 'Save'),
                                      style: TextButton.styleFrom(
                                        foregroundColor: AppTheme.primaryAccent,
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: AppSpace.sm),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        textStyle: const TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600),
                                      ),
                                    ),
                                  );
                                },
                              )
                            : null,
                      ),
                      if (post.description.trim().isNotEmpty) ...[
                        const SizedBox(height: 24),
                        _SectionHeader(title: _aboutHeader),
                        const SizedBox(height: 10),
                        _ExpandableText(text: post.description.trim(), isDark: isDark),
                      ],
                      ..._buildDetailsSection(isDark),
                      if (post.type == PostType.request &&
                          post.price > 0 &&
                          PaymentCopy.protectionApplies(post.status)) ...[
                        const SizedBox(height: 24),
                        _PaymentProtectionCard(isDark: isDark, isAuthor: isAuthor),
                      ],
                      // Applicants: for EVERY listing that takes them, which is
                      // requests and job posts alike. This condition used to
                      // read `post.type == PostType.request`, so a job author
                      // opening their own post from Discover was shown nothing
                      // to manage, the bug this whole change exists to fix.
                      if (listingTakesApplications(post.type) && isAuthor) ...[
                        const SizedBox(height: 24),
                        _ApplicantsSection(
                          post: post,
                          isDark: isDark,
                          overrideSelectedId: _selectedProviderId,
                          onProviderSelected: (String userId) {
                            setState(() => _selectedProviderId = userId);
                            // Refresh feed in background so cards are up to date.
                            context.read<AppProvider>().loadPosts();
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: const Row(
                                  children: [
                                    Icon(AppIcons.successFilled, color: Colors.white, size: 18),
                                    SizedBox(width: 10),
                                    Flexible(
                                        child: Text(
                                            'Provider selected. Tap "Secure Service" to pay.')),
                                  ],
                                ),
                                backgroundColor: AppTheme.successGreen,
                                behavior: SnackBarBehavior.floating,
                                shape: RoundedRectangleBorder(
                                    borderRadius: AppRadius.mdAll),
                              ),
                            );
                          },
                          onChatWithApplicant: (applicantUserId, applicantName,
                              applicantAvatarUrl) async {
                            await openChatWithUser(
                              context,
                              post.id,
                              applicantUserId,
                              otherUserName: applicantName,
                              otherUserAvatar: applicantAvatarUrl,
                              postTitle: post.title,
                            );
                          },
                        ),
                      ],
                      if (post.type == PostType.request &&
                          _selectedProviderId != null &&
                          _jobStatus != null) ...[
                        const SizedBox(height: 20),
                        _JobStatusCard(
                          status: _jobStatus!,
                          isDark: isDark,
                          isAuthor: isAuthor,
                          postStatus: post.status,
                        ),
                      ],
                      // Route to the money/timeline view. Profile → My Posts
                      // used to open that screen DIRECTLY, which is why it and
                      // Discover disagreed; now every entry point lands here
                      // and the lifecycle stays one tap away for the people the
                      // backend scopes it to (author and selected provider).
                      if ((isAuthor || isSelectedProvider) &&
                          post.status.isNotEmpty &&
                          post.status != 'open') ...[
                        const SizedBox(height: 20),
                        _LifecycleLink(post: post, isDark: isDark),
                      ],
                      const SizedBox(height: 12),
                    ],
                  ),
                ),
              ),
            ],
          ),
          bottomNavigationBar: _buildActionBar(
            context,
            isDark: isDark,
            isAuthor: isAuthor,
            isOffline: isOffline,
            currentUserId: currentUserId,
            showPayButton: showPayButton,
            isSelectedProvider: isSelectedProvider,
          ),
        );
      },
    );
  }

  // ── App bar / media header ─────────────────────────────────────────────────

  Widget _buildAppBar(BuildContext context, bool isDark, bool isAuthor) {
    final surface = isDark ? AppTheme.darkSurface : AppTheme.lightSurface;
    final hasImages = post.images.isNotEmpty;
    return SliverAppBar(
      pinned: true,
      elevation: 0,
      expandedHeight: hasImages ? 300 : null,
      backgroundColor: surface,
      surfaceTintColor: Colors.transparent,
      leading: _CircleIconButton(
        icon: AppIcons.back,
        label: 'Back',
        isDark: isDark,
        onScrim: hasImages,
        onTap: () => Navigator.pop(context),
      ),
      actions: [
        if (!isAuthor)
          ListenableBuilder(
            listenable: SavedService.instance,
            builder: (context, _) {
              final saved = SavedService.instance.isPostSaved(post.id);
              return _CircleIconButton(
                icon: saved
                    ? AppIcons.savedActive
                    : AppIcons.saved,
                label: saved ? 'Saved. Remove from saved' : 'Save',
                isDark: isDark,
                onScrim: hasImages,
                color: saved ? AppTheme.primaryAccent : null,
                onTap: () {
                  AuthGuard.requireAuth(
                    context,
                    action: 'save this post',
                    onAuthenticated: () => _toggleSaved(
                      context,
                      () => SavedService.instance.togglePost(
                        context.read<AuthProvider>().currentUserId ?? '',
                        post.id,
                        category: post.category.name,
                        authorId: post.authorUserId,
                      ),
                    ),
                  );
                },
              );
            },
          ),
        // Report, behind a ⋮ rather than a flag in the bar: it is an action
        // most people never need, and a flag beside Save reads as an accusation
        // hanging over every listing.
        if (!isAuthor && post.authorUserId.isNotEmpty)
          _CircleIconButton(
            icon: AppIcons.more,
            label: 'More options',
            isDark: isDark,
            onScrim: hasImages,
            onTap: () => ReportMenu.show(context, [
              ReportTarget.post(postId: post.id, title: post.title),
              ReportTarget.user(userId: post.authorUserId, name: post.authorName, postId: post.id),
            ]),
          ),
        if (isAuthor)
          _CircleIconButton(
            icon: AppIcons.delete,
            label: 'Delete this post',
            isDark: isDark,
            onScrim: hasImages,
            color: AppTheme.errorRed,
            // One delete at a time: the button stayed live while it ran.
            onTap: () => OneAtATime.run('delete-post:${post.id}', () async {
              final deleted = await confirmAndDeletePost(context, post);
              if (deleted && context.mounted) Navigator.pop(context);
            }),
          ),
        const SizedBox(width: 8),
      ],
      flexibleSpace: hasImages
          ? FlexibleSpaceBar(
              collapseMode: CollapseMode.parallax,
              background: _ImageCarousel(images: post.images),
            )
          : null,
    );
  }

  // ── The author's type correction ──────────────────────────────────────────

  /// Shown to the author only when [ownerTypeCorrection] finds the listing's
  /// own words reading as the other kind: a correction, never a free switch.
  Widget _buildTypeSwitch() {
    final to = ownerTypeCorrection(
      type: post.type,
      status: post.status,
      selectedProviderId: _selectedProviderId,
      applicationCount: post.applications.length,
      title: post.title,
      description: post.description,
    );
    if (to == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: AppSpace.xs),
      child: _TypeSwitchRow(
        post: post,
        to: to,
        onChanged: (updated) {
          if (mounted) setState(() => _edited = updated);
        },
      ),
    );
  }

  // ── Identity row: big type badge + urgency + posted time ──────────────────

  Widget _buildIdentityRow(bool isDark) {
    final tertiary = isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;
    return Row(
      children: [
        _TypeBadge(label: post.typeDisplayLabel, color: post.typeBadgeColor),
        const SizedBox(width: 8),
        if (post.type == PostType.request)
          _MetaChip(
            label: post.urgencyText,
            color: post.urgencyColor,
            dot: true,
          ),
        const Spacer(),
        Text(
          formatRelativeTime(post.createdAt),
          style: TextStyle(color: tertiary, fontSize: 12.5),
        ),
      ],
    );
  }

  Widget _buildCategoryRow(bool isDark) {
    final secondary = isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;
    return Row(
      children: [
        Icon(post.category.icon, size: 16, color: AppTheme.primaryAccent),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            post.category.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: secondary,
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }

  // ── Structured details ────────────────────────────────────────────────────

  List<Widget> _buildDetailsSection(bool isDark) {
    final rows = <(IconData, String, String)>[
      (AppIcons.location, 'Location', post.location),
      if (post.type == PostType.job && post.employmentType != null)
        (AppIcons.profession, 'Employment', post.employmentType!.displayLabel),
      for (final row in attributeDetailRows(
        schema: CategorySchemaService.instance.schemaFor(post.category.name),
        postType: post.type.name,
        attributes: post.attributes,
      ))
        (AppIcons.success, row.label, row.value),
    ];
    if (rows.isEmpty) return const [];
    return [
      const SizedBox(height: 24),
      const _SectionHeader(title: 'Details'),
      const SizedBox(height: 10),
      Container(
        decoration: BoxDecoration(
          color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
          borderRadius: AppRadius.lgAll,
          border: Border.all(
              color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
        ),
        child: Column(
          children: [
            // No line between rows: the tile's own padding separates them.
            const SizedBox(height: AppSpace.xs),
            for (final row in rows)
              _DetailTile(
                icon: row.$1,
                label: row.$2,
                value: row.$3,
                isDark: isDark,
              ),
            const SizedBox(height: AppSpace.xs),
          ],
        ),
      ),
    ];
  }

  // ── Sticky bottom action bar ──────────────────────────────────────────────

  Widget _buildActionBar(
    BuildContext context, {
    required bool isDark,
    required bool isAuthor,
    required bool isOffline,
    required String currentUserId,
    required bool showPayButton,
    required bool isSelectedProvider,
  }) {
    final surface = isDark ? AppTheme.darkSurface : AppTheme.lightSurface;

    // See [_appliedChecked]: the shared set answers at once; this screen's own
    // check only matters while that set is still unknown.
    final hasApplied =
        context.select<AppProvider, bool>((p) => p.hasAppliedTo(post.id));
    final setKnown = context
        .select<AppProvider, bool>((p) => p.appliedStateKnown(currentUserId));
    final appliedKnown = hasApplied || _appliedResolved || setKnown;

    final hireBar = _hireAgainBar(
      isAuthor: isAuthor,
      isSelectedProvider: isSelectedProvider,
      currentUserId: currentUserId,
    );
    final hireOptions = _hireOptions;

    final finishedJob = isAuthor && post.status == 'completed';

    Widget content;
    if (hireBar != null) {
      content = hireBar;
    } else if (finishedJob &&
        hireOptions != null &&
        hireOptions.available &&
        hireOptions.pendingPostId == null) {
      // A finished job: the next one with the same provider is one tap away.
      content = _hireAgainButton(hireOptions);
    } else if (finishedJob && _hireOptionsChecked && !_hireOptionsKnown) {
      // Not known yet whether this provider can be hired again (opened before
      // My posts had asked, from a notification say): hold the bar's space
      // and show nothing, never a state that changes a moment later.
      content = const SizedBox(height: 52);
    } else if (isAuthor && showPayButton) {
      content = _SecureServiceButton(
        key: ValueKey('secure-$_paymentRefreshTick'),
        post: post,
        // A finished job was paid for: say so on the first frame instead of
        // asking the server behind a spinner.
        knownSecured: post.status == 'completed',
        buyerUserId: currentUserId,
        providerUserId: _selectedProviderId,
        isOffline: isOffline,
        onTap: (normalizedPhone) {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => PaymentScreen(
                postId: post.id,
                postTitle: post.title,
                amount: post.price,
                buyerUserId: currentUserId,
                buyerPhone: normalizedPhone,
              ),
            ),
          ).then((_) {
            // Re-check payment status + lifecycle when the user comes back.
            if (mounted) {
              setState(() => _paymentRefreshTick++);
              _refreshJobStatus();
            }
          });
        },
      );
    } else if (isAuthor && (_jobStatus?.isPendingApproval ?? false)) {
      content = SizedBox(
        width: double.infinity,
        height: 52,
        child: ElevatedButton.icon(
          icon: const Icon(AppIcons.review, size: 20),
          label: const Text('Review Completion'),
          style: ElevatedButton.styleFrom(
            backgroundColor: AppTheme.warningOrange,
            foregroundColor: Colors.white,
            elevation: 0,
            shape:
                RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
          ),
          onPressed: () {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => ApproveOrDisputeScreen(
                  postId: post.id,
                  postTitle: post.title,
                  clientUserId: currentUserId,
                  providerNote: _jobStatus?.providerNote,
                  amount: post.price,
                ),
              ),
            ).then((_) => _refreshJobStatus());
          },
        ),
      );
    } else if (isSelectedProvider && !_jobStatusKnown) {
      // Not known yet whether they already marked it done: hold the space.
      content = const SizedBox(height: 52);
    } else if (isSelectedProvider && _jobStatus == null) {
      content = SizedBox(
        width: double.infinity,
        height: 52,
        child: OutlinedButton.icon(
          icon: const Icon(AppIcons.completedWork, size: 20),
          label: const Text('Mark Job Done'),
          style: OutlinedButton.styleFrom(
            foregroundColor: AppTheme.successGreen,
            side: const BorderSide(color: AppTheme.successGreen),
            shape:
                RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
          ),
          onPressed: () {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => MarkCompleteScreen(
                  postId: post.id,
                  postTitle: post.title,
                  providerUserId: currentUserId,
                ),
              ),
            ).then((_) => _refreshJobStatus());
          },
        ),
      );
    } else if (!isAuthor &&
        hasApplied &&
        listingTakesApplications(post.type)) {
      content = Container(
        width: double.infinity,
        height: 52,
        decoration: BoxDecoration(
          color: AppTheme.successGreen.withValues(alpha: 0.10),
          borderRadius: AppRadius.mdAll,
          border: Border.all(color: AppTheme.successGreen.withValues(alpha: 0.45)),
        ),
        child: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(AppIcons.successFilled, color: AppTheme.successGreen, size: 20),
            SizedBox(width: 8),
            Text(
              'You already applied',
              style: TextStyle(
                color: AppTheme.successGreen,
                fontWeight: FontWeight.w600,
                fontSize: 14,
              ),
            ),
          ],
        ),
      );
    } else if (!isAuthor &&
        !appliedKnown &&
        currentUserId.isNotEmpty &&
        listingTakesApplications(post.type)) {
      // Not known yet whether this viewer applied: hold the bar's space and
      // show nothing, rather than a button that may turn into "You already
      // applied" a moment later. Only reachable before the applied set has
      // been read once on this install (it is on disk after that).
      content = const SizedBox(height: 52);
    } else if (!isAuthor &&
        !listingIsOpen(type: post.type, status: post.status)) {
      // No `alignment` here: in the bottom bar it makes the Container take all
      // the height it is offered, so the note filled the whole screen (seen
      // on the S20+ after a provider declined, 2026-12-05). The text centres.
      content = Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 15),
        decoration: BoxDecoration(
          color: AppTheme.primaryAccent.withValues(alpha: 0.10),
          borderRadius: AppRadius.mdAll,
        ),
        child: Text(
          // Same sentence the feed shows when it declines to navigate here, so
          // a user who taps "View" is not told two different things.
          closedListingReason(post) ?? 'This listing is closed.',
          textAlign: TextAlign.center,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      );
    } else if (!isAuthor) {
      // Full-width CTA. The price deliberately does NOT repeat here, it is
      // already prominent in the price card above; echoing it in the bar
      // squeezed the CTA label into truncation on narrow screens. (The owner's
      // "Secure Service · KES total" keeps its number because that is the
      // actual charge incl. platform fee, not an echo.)
      content = SizedBox(
        width: double.infinity,
        height: 52,
        child: ElevatedButton.icon(
          onPressed: () {
            AuthGuard.requireAuth(
              context,
              action: switch (post.type) {
                PostType.request => 'offer service on this request',
                PostType.job => 'apply for this job',
                PostType.offer => 'request this service',
              },
              // Jobs go through the SAME guarded apply flow as requests (it was
              // "Contact Poster" here while the Jobs tab said "Apply", two
              // answers for one listing). Offers are enquired about in chat.
              onAuthenticated: () => listingTakesApplications(post.type)
                  ? applyToListing(context, post)
                  : openPrivateChat(context, post),
            );
          },
          style: ElevatedButton.styleFrom(
            elevation: 0,
            textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
            shape:
                RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
          ),
          icon: Icon(
            switch (post.type) {
              PostType.offer => AppIcons.listing,
              PostType.job => AppIcons.send,
              PostType.request => AppIcons.send,
            },
            size: 20,
          ),
          label: Text(
            switch (post.type) {
              PostType.offer => 'Request Service',
              PostType.job => 'Apply for this Job',
              PostType.request => 'Offer Service',
            },
            maxLines: 1,
            overflow: TextOverflow.visible,
            softWrap: false,
          ),
        ),
      );
    } else if (listingTakesApplications(post.type)) {
      // Author of a request or a JOB POST with no selection yet. One full-size
      // element, the applicant count folds into the button label (the
      // Applicants section above already shows the detail; a side-by-side text
      // + small button squeezed both).
      //
      // Gating this on `request` is what produced the reported bug: a job
      // author reached the `else` below and was told "You posted this job",
      // with their applicants sitting unreachable on the same screen.
      final count = post.applications.length;
      content = count == 0
          ? Container(
              height: 52,
              alignment: Alignment.center,
              child: Text(
                post.type == PostType.job
                    ? 'No applicants yet. They will appear here'
                    : 'No offers yet. Providers will apply here',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: isDark
                      ? AppTheme.darkTextSecondary
                      : AppTheme.lightTextSecondary,
                ),
              ),
            )
          : SizedBox(
              width: double.infinity,
              height: 52,
              child: FilledButton.tonalIcon(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ApplicationsScreen(
                        postId: post.id,
                        postTitle: post.title,
                        authorUserId: currentUserId,
                      ),
                    ),
                  );
                },
                style: FilledButton.styleFrom(
                  textStyle: const TextStyle(
                      fontSize: 15.5, fontWeight: FontWeight.w700),
                  shape: RoundedRectangleBorder(
                      borderRadius: AppRadius.mdAll),
                ),
                icon: const Icon(AppIcons.applicants, size: 20),
                label: Text(
                  'Manage $count ${count == 1 ? 'Applicant' : 'Applicants'}',
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            );
    } else {
      // Author viewing their own OFFER. An offer has no applicants and no
      // lifecycle, it is a standing advert, so a statement is the honest
      // answer here. (Jobs no longer land in this branch.)
      content = Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(AppIcons.info,
              size: 16,
              color:
                  isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary),
          const SizedBox(width: 8),
          Text(
            'You posted this ${listingNoun(post.type)}',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color:
                  isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
            ),
          ),
        ],
      );
    }

    return Container(
      // No top rule: the bar's surface tone against the page is the edge.
      color: surface,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: content,
        ),
      ),
    );
  }
}

// ─── Media header ─────────────────────────────────────────────────────────────

class _ImageCarousel extends StatefulWidget {
  final List<String> images;

  const _ImageCarousel({required this.images});

  @override
  State<_ImageCarousel> createState() => _ImageCarouselState();
}

class _ImageCarouselState extends State<_ImageCarousel> {
  int _page = 0;
  Offset _doubleTapAt = Offset.zero;
  bool _warmed = false;

  /// Decode every photo now, while the post is being read, so tapping one
  /// opens the gallery from memory with no wait (utils/post_photos.dart).
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_warmed) return;
    _warmed = true;
    warmPostPhotos(context, widget.images);
  }

  /// Tap opens the photo; DOUBLE-tap opens it already zoomed in on the spot
  /// touched. The header is too small to zoom in place, and before this the
  /// first tap of a double-tap opened the gallery and the second was lost.
  void _open(int index, {({Offset at, Size preview})? zoomedAt}) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _FullScreenGallery(
          images: widget.images,
          initialIndex: index,
          zoomedAt: zoomedAt,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) => Stack(
      fit: StackFit.expand,
      children: [
        PageView.builder(
          itemCount: widget.images.length,
          onPageChanged: (i) => setState(() => _page = i),
          itemBuilder: (context, index) => GestureDetector(
            onTap: () => _open(index),
            onDoubleTapDown: (d) => _doubleTapAt = d.localPosition,
            onDoubleTap: () =>
                _open(index, zoomedAt: (at: _doubleTapAt, preview: box.biggest)),
            child: CachedNetworkImage(
              imageUrl: displayPhotoUrl(widget.images[index]),
              fit: BoxFit.cover,
              // The card's thumbnail until the sharp photo is decoded, never
              // a spinner over an empty box.
              fadeInDuration: const Duration(milliseconds: 120),
              fadeOutDuration: Duration.zero,
              placeholderFadeInDuration: Duration.zero,
              placeholder: (_, __) => ColoredBox(
                color: AppTheme.darkCard,
                child: PostPhotoPlaceholder(
                    storedUrl: widget.images[index], fit: BoxFit.cover),
              ),
              errorWidget: (_, __, ___) => Container(
                color: AppTheme.darkCard,
                child: const Icon(AppIcons.imageMissing,
                    color: AppTheme.darkTextTertiary),
              ),
            ),
          ),
        ),
        // Bottom scrim so the page indicator reads on any photo.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: 64,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black.withValues(alpha: 0.35)],
                ),
              ),
            ),
          ),
        ),
        if (widget.images.length > 1) ...[
          Positioned(
            bottom: 12,
            left: 0,
            right: 0,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < widget.images.length; i++)
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    width: i == _page ? 18 : 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: i == _page
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.55),
                      borderRadius: AppRadius.pillAll,
                    ),
                  ),
              ],
            ),
          ),
          Positioned(
            right: 12,
            bottom: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.55),
                borderRadius: AppRadius.pillAll,
              ),
              child: Text(
                '${_page + 1}/${widget.images.length}',
                style: const TextStyle(
                    color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ],
      ),
    );
  }
}

/// Full-screen swipeable, zoomable gallery, every photo is a [ZoomableImage].
class _FullScreenGallery extends StatefulWidget {
  final List<String> images;
  final int initialIndex;

  /// Set when the gallery was opened by a double-tap on the post's header:
  /// where on the header it landed and the header's size. The gallery then
  /// opens zoomed in on that same detail of the photo.
  final ({Offset at, Size preview})? zoomedAt;

  const _FullScreenGallery({
    required this.images,
    required this.initialIndex,
    this.zoomedAt,
  });

  @override
  State<_FullScreenGallery> createState() => _FullScreenGalleryState();
}

class _FullScreenGalleryState extends State<_FullScreenGallery> {
  late final PageController _controller =
      PageController(initialPage: widget.initialIndex);
  late int _page = widget.initialIndex;

  /// While a photo is zoomed the pager stands down, so a sideways drag pans
  /// the photo instead of turning the page. Zoom out (double-tap or pinch) to
  /// swipe again.
  bool _zoomed = false;

  final _initialPhoto = GlobalKey<ZoomableImageState>();
  ImageStream? _sizeStream;
  ImageStreamListener? _sizeListener;

  @override
  void initState() {
    super.initState();
    if (widget.zoomedAt != null) _zoomWhenSized();
  }

  /// Finish the header's double-tap: once the photo's own size is known,
  /// zoom the viewer in on the pixel that was tapped. The header just showed
  /// this photo, so it normally resolves from the image cache at once; if it
  /// cannot be sized the gallery simply opens unzoomed.
  void _zoomWhenSized() {
    final stream = CachedNetworkImageProvider(displayPhotoUrl(widget.images[widget.initialIndex]))
        .resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) {
        final image = Size(info.image.width / info.scale, info.image.height / info.scale);
        info.dispose();
        _stopSizing();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final tap = widget.zoomedAt;
          final viewer = _initialPhoto.currentContext?.size;
          if (!mounted || tap == null || viewer == null || _page != widget.initialIndex) return;
          _initialPhoto.currentState?.zoomIn(previewPointInViewer(
            tap: tap.at,
            preview: tap.preview,
            viewer: viewer,
            image: image,
          ));
        });
      },
      onError: (_, __) => _stopSizing(),
    );
    _sizeStream = stream;
    _sizeListener = listener;
    stream.addListener(listener);
  }

  void _stopSizing() {
    final listener = _sizeListener;
    if (listener != null) _sizeStream?.removeListener(listener);
    _sizeStream = null;
    _sizeListener = null;
  }

  @override
  void dispose() {
    _stopSizing();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          PageView.builder(
            controller: _controller,
            physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
            itemCount: widget.images.length,
            onPageChanged: (i) => setState(() => _page = i),
            itemBuilder: (context, index) => ZoomableImage(
              key: index == widget.initialIndex ? _initialPhoto : null,
              onZoomChanged: (zoomed) => setState(() => _zoomed = zoomed),
              child: Center(
                child: CachedNetworkImage(
                  imageUrl: displayPhotoUrl(widget.images[index]),
                  fit: BoxFit.contain,
                  fadeInDuration: const Duration(milliseconds: 120),
                  fadeOutDuration: Duration.zero,
                  placeholderFadeInDuration: Duration.zero,
                  placeholder: (_, __) => PostPhotoPlaceholder(
                    storedUrl: widget.images[index],
                    fit: BoxFit.contain,
                    spinnerColor: Colors.white70,
                  ),
                  errorWidget: (_, __, ___) => const Icon(
                      AppIcons.imageMissing,
                      color: Colors.white54),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(AppIcons.close, color: Colors.white),
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black.withValues(alpha: 0.4),
                    ),
                  ),
                  if (widget.images.length > 1)
                    Container(
                      margin: const EdgeInsets.only(right: 8),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.4),
                        borderRadius: AppRadius.pillAll,
                      ),
                      child: Text(
                        '${_page + 1} / ${widget.images.length}',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ─── Small building blocks ────────────────────────────────────────────────────

class _CircleIconButton extends StatelessWidget {
  final IconData icon;

  /// What a screen reader says. Required: an icon alone is announced as a
  /// nameless "Button", found on device 2026-10-29 for Back and Delete.
  final String label;
  final bool isDark;
  final bool onScrim;
  final Color? color;
  final VoidCallback onTap;

  const _CircleIconButton({
    required this.icon,
    required this.label,
    required this.isDark,
    required this.onScrim,
    required this.onTap,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final fg = color ??
        (onScrim
            ? Colors.white
            : (isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary));
    final bg = onScrim
        ? Colors.black.withValues(alpha: 0.35)
        : (isDark ? AppTheme.darkCard : AppTheme.lightBackground)
            .withValues(alpha: 0.9);
    return Center(
      child: Material(
        color: bg,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 38,
            height: 38,
            child: Icon(icon, size: 20, color: fg, semanticLabel: label),
          ),
        ),
      ),
    );
  }
}

/// "This reads like an offer. Change to an offer", for the author of an open
/// listing that nobody has responded to yet, whose words read as the other
/// kind ([ownerTypeCorrection]).
///
/// Confirms first, because the change alters what people can do with the
/// listing (send an offer, or message the provider), then writes through the
/// database's rules (migration 145) and puts the server's copy back on screen
/// and in every list AppProvider holds.
class _TypeSwitchRow extends StatefulWidget {
  const _TypeSwitchRow({
    required this.post,
    required this.to,
    required this.onChanged,
  });

  final PostModel post;
  final PostType to;
  final ValueChanged<PostModel> onChanged;

  @override
  State<_TypeSwitchRow> createState() => _TypeSwitchRowState();
}

class _TypeSwitchRowState extends State<_TypeSwitchRow> {
  bool _busy = false;

  String get _action =>
      widget.to == PostType.offer ? 'Change to an offer' : 'Change to a request';

  /// One change at a time ([OneAtATime]); `_busy` is only set after the
  /// vetting check, which waits on the network (audit 2026-12-14).
  Future<void> _confirmAndChange() =>
      OneAtATime.run('post-type:${widget.post.id}', _confirmAndChangeOnce);

  Future<void> _confirmAndChangeOnce() async {
    final toOffer = widget.to == PostType.offer;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(toOffer ? 'Change to an offer?' : 'Change to a request?'),
        content: Text(
          toOffer
              ? 'It will show as ${PostType.offer.kindLabel}. People who need this work can message you about it.'
              : 'It will show as ${PostType.request.kindLabel}. Providers can send you offers for it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Change'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    // Offering care or in-home work needs a check (migration 135): asked
    // before the write, not read back as a refusal after it.
    if (toOffer) {
      final uid = context.read<AuthProvider>().currentUserId ?? '';
      final vetted = await ensureVettedFor(
        context,
        uid: uid,
        categoryName: widget.post.category.name,
        applying: false,
      );
      if (!mounted || !vetted) return;
    }

    final appProvider = context.read<AppProvider>();
    setState(() => _busy = true);
    try {
      final updated = await PostService.changeType(widget.post.id, widget.to);
      if (!mounted) return;
      appProvider.applyPostEdit(updated);
      widget.onChanged(updated);
      ActionFeedback.success(context, 'Now showing as ${updated.type.kindLabel}.');
    } catch (e) {
      if (!mounted) return;
      ActionFeedback.failure(context, e, context_: ErrorContext.save);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    // Says WHY it is offered: the words read as the other kind.
    final reads = widget.to == PostType.offer
        ? 'This reads like an offer.'
        : 'This reads like a request.';
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          reads,
          style: AppTypeScale.bodyS.copyWith(
            fontFamily: AppTypeScale.family,
            color: c.contentTertiary,
          ),
        ),
        TextButton(
          onPressed: _busy ? null : _confirmAndChange,
          child: Text(_busy ? 'Changing…' : _action),
        ),
      ],
    );
  }
}

/// The large post-type identity badge (NEEDS HELP / OFFERING / HIRING).
class _TypeBadge extends StatelessWidget {
  final String label;
  final Color color;

  const _TypeBadge({required this.label, required this.color});

  /// TYPOGRAPHIC, NOT CHROMATIC.
  ///
  /// This was a solid fill in Material 2014's `#2196F3` / `#4CAF50` /
  /// `#9C27B0`, white caps at w800 with 1.1 letter-spacing, which made the
  /// least informative element on the screen the loudest. The card below the
  /// title already says what kind of listing this is, and so does the verb on
  /// the action bar ("Offer Service" / "Enquire" / "Apply").
  ///
  /// `color` is still accepted so callers are unchanged, and deliberately
  /// ignored: the badge no longer encodes type in hue.
  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Text(
      label.toUpperCase(),
      style: AppTypeScale.meta.copyWith(
        fontFamily: AppTypeScale.family,
        color: c.contentTertiary,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.8,
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  final String label;
  final Color color;
  final bool dot;

  const _MetaChip({required this.label, required this.color, this.dot = false});

  @override
  Widget build(BuildContext context) {
    // Type, not a tinted box: a dot and a word in the tone colour, the same
    // weight as the OFFER / REQUEST label it sits beside.
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (dot) ...[
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
        ],
        Text(
          label,
          style: AppTypeScale.meta.copyWith(
            fontFamily: AppTypeScale.family,
            color: color,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: Theme.of(context)
          .textTheme
          .titleMedium
          ?.copyWith(fontWeight: FontWeight.w700),
    );
  }
}

/// Price block, the money question answered up front, in the intent's own
/// language (Budget / Starting price / Salary).
class _PriceBlock extends StatelessWidget {
  final PostModel post;
  final bool isDark;

  const _PriceBlock({required this.post, required this.isDark});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    // A PRICE IS NOT A SUCCESS.
    //
    // This was a green-tinted, green-bordered box with a 21px w800 green
    // number, the most decorated element on the screen, in the colour the
    // app uses for "completed" and "paid out", spent on a figure that is
    // simply a fact. Worse, "Open to offers", the ABSENCE of a budget,
    // rendered in exactly the same celebratory green.
    //
    // Green now means settled. A price is ink, on the same surface as
    // everything else, at a size that makes it the first thing read.
    final value = detailMoneyValue(
      type: post.type,
      price: post.price,
      pricingType: post.pricingType,
    );
    //
    // NO BOX, AND NOTHING BESIDE IT. The price used to share a card's width
    // with two chips ("Accepts M-Pesa", "Not yet verified"), which squeezed
    // "From KES 150 · Per day" into a one-word-per-line column five lines
    // tall. It is now flat type under the title, with the full width to
    // itself; the vetting state lives once, under the provider's name.
    //
    // Any unpriced listing is a placeholder ("Open to offers", "Ask for a
    // quote", "Negotiable"), not only the request one this used to test for.
    final isPlaceholder = post.price <= 0;
    final acceptsMpesa = post.type == PostType.offer && post.authorHasPhone;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          detailMoneyLabel(post.type),
          style: AppTypeScale.meta.copyWith(
            fontFamily: AppTypeScale.family,
            color: c.contentTertiary,
          ),
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          value,
          style: AppTypeScale.mono.copyWith(
            fontFamily: AppTypeScale.family,
            fontSize: isPlaceholder ? 18 : 24,
            height: 1.25,
            fontWeight: isPlaceholder ? FontWeight.w500 : FontWeight.w600,
            color: isPlaceholder ? c.contentSecondary : c.contentPrimary,
          ),
        ),
        if (acceptsMpesa) ...[
          const SizedBox(height: AppSpace.xs),
          Text(
            'Accepts M-Pesa',
            style: AppTypeScale.bodyS.copyWith(
              fontFamily: AppTypeScale.family,
              color: c.contentSecondary,
            ),
          ),
        ],
      ],
    );
  }
}

/// Who is behind this post, avatar, name, live reputation.
class _AuthorCard extends StatelessWidget {
  final PostModel post;
  final bool isDark;
  final Widget? trailing;

  const _AuthorCard({required this.post, required this.isDark, this.trailing});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final roleLabel = switch (post.type) {
      PostType.offer => 'Service provider',
      PostType.job => 'Hiring',
      PostType.request => 'Posted by',
    };
    final explanation = listingVettingExplanation(post);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpace.lg),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.lgAll,
        border: Border.all(color: c.borderHairline),
      ),
      // THE TRUST BLOCK SITS UNDER THE NAME, ACROSS THE FULL CARD.
      //
      // This is the screen where a stranger decides to let another stranger
      // into their home, and it used to carry a name, an avatar and a single
      // compact line, which renders as *nothing at all* for a provider with
      // no reviews. The facts the platform already computes were not on it.
      //
      // `ReputationTrustBlock` was written for exactly this job and was
      // rendered by NOTHING in the entire app. It states the tier, the
      // completed-job count and the review count as separate concepts, so "new
      // provider" reads as new rather than as bad. It wraps, so it needs the
      // card's full width rather than the narrow column beside the avatar.
      //
      // The vetting state is said ONCE, here, as type under the name. It used
      // to appear as a chip in the price card, a chip under the name AND a
      // sentence restating it, three copies of "not yet verified".
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 24,
                backgroundColor: c.surfaceSunken,
                // Disk-cached and decoded at 48 dp, not a plain NetworkImage
                // that downloaded the face again every session (2026-12-05).
                backgroundImage: post.authorAvatar.isNotEmpty
                    ? smallAvatarProvider(post.authorAvatar)
                    : null,
                child: post.authorAvatar.isEmpty
                    ? Text(
                        post.authorName.isNotEmpty
                            ? post.authorName[0].toUpperCase()
                            : '?',
                        style: TextStyle(
                          color: c.contentSecondary,
                          fontWeight: FontWeight.w600,
                          fontSize: 17,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: AppSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      roleLabel,
                      style: AppTypeScale.meta.copyWith(
                        fontFamily: AppTypeScale.family,
                        color: c.contentTertiary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      post.authorName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypeScale.headingS.copyWith(
                        fontFamily: AppTypeScale.family,
                        fontSize: 17,
                        color: c.contentPrimary,
                      ),
                    ),
                    // Provider vetting (migration 135): "Care checked" /
                    // "ID verified", or the caution label on an offer.
                    if (listingVettingLabel(post) != null) ...[
                      const SizedBox(height: AppSpace.xs),
                      VettingLine(post: post),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: AppSpace.sm),
                trailing!,
              ],
            ],
          ),
          if (explanation != null) ...[
            const SizedBox(height: AppSpace.md),
            Text(
              explanation,
              style: AppTypeScale.bodyS.copyWith(
                fontFamily: AppTypeScale.family,
                color: c.contentTertiary,
              ),
            ),
          ],
          const SizedBox(height: AppSpace.lg),
          ReputationTrustBlock(providerId: post.authorUserId),
        ],
      ),
    );
  }
}

/// Collapsible description, expands past 6 lines only when the text needs it.
class _ExpandableText extends StatefulWidget {
  final String text;
  final bool isDark;

  const _ExpandableText({required this.text, required this.isDark});

  @override
  State<_ExpandableText> createState() => _ExpandableTextState();
}

class _ExpandableTextState extends State<_ExpandableText> {
  static const _collapsedLines = 6;
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 14.5,
      height: 1.55,
      color: widget.isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: _collapsedLines,
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: constraints.maxWidth);
        final overflows = painter.didExceedMaxLines;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.text,
              style: style,
              maxLines: _expanded ? null : _collapsedLines,
              overflow: _expanded ? null : TextOverflow.ellipsis,
            ),
            if (overflows)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: GestureDetector(
                  onTap: () => setState(() => _expanded = !_expanded),
                  child: Text(
                    _expanded ? 'Show less' : 'Read more',
                    style: const TextStyle(
                      color: AppTheme.primaryAccent,
                      fontWeight: FontWeight.w600,
                      fontSize: 13.5,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _DetailTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final bool isDark;

  const _DetailTile({
    required this.icon,
    required this.label,
    required this.value,
    required this.isDark,
  });

  @override
  Widget build(BuildContext context) {
    final textPrimary = isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;
    final secondary = isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      child: Row(
        children: [
          // A plain glyph. It used to be a tinted rounded square, and every
          // row in the card got the same tint, so the squares differentiated
          // nothing and cost 46 px of row width each.
          Icon(icon, size: 18, color: AppColors.of(context).contentTertiary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: secondary),
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Trust explainer for paid requests, outcome language, not financial jargon.
class _PaymentProtectionCard extends StatelessWidget {
  final bool isDark;

  /// Which side of the money the reader is on.
  ///
  /// TWO PEOPLE READ THIS CARD AND THEY ARE NOT DOING THE SAME THING.
  /// It used to take no role at all, so a provider looking at a request they
  /// might offer service on was told to "pay through Help24" and that "the
  /// provider is paid only after YOUR approval", the buyer's script, read by
  /// the person being paid. Verified on the S20+: the same screen that says
  /// "Offer Service" carried the client's wording verbatim.
  final bool isAuthor;

  const _PaymentProtectionCard({required this.isDark, required this.isAuthor});

  @override
  Widget build(BuildContext context) {
    final secondary = isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.successGreen.withValues(alpha: 0.07),
        borderRadius: AppRadius.lgAll,
        border: Border.all(color: AppTheme.successGreen.withValues(alpha: 0.30)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(AppIcons.verified,
              color: AppTheme.successGreen, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  PaymentCopy.protectionTitle(isAuthor: isAuthor),
                  style: const TextStyle(
                    color: AppTheme.successGreen,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  PaymentCopy.protectionBody(isAuthor: isAuthor),
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: secondary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Link to the Job Lifecycle Detail, payment, completion, dispute, timeline.
///
/// That screen is the money view; this one is the listing view. Profile → My
/// Posts used to open it *instead of* the listing, which is how the same job
/// came to have two different "owner experiences". It is now reached from here,
/// so there is one destination and no lost capability.
class _LifecycleLink extends StatelessWidget {
  final PostModel post;
  final bool isDark;

  const _LifecycleLink({required this.post, required this.isDark});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        onPressed: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => JobLifecycleScreen(postId: post.id, postTitle: post.title),
          ),
        ),
        icon: const Icon(AppIcons.history, size: 18),
        label: const Text('Job status & payment'),
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(vertical: 13),
          shape: RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
        ),
      ),
    );
  }
}

// ─── Applicants (request owner), moved unchanged from the old sheet ─────────

class _ApplicantsSection extends StatefulWidget {
  final PostModel post;
  final bool isDark;
  final String? overrideSelectedId;

  /// Whether choosing an applicant starts the escrow lifecycle (select →
  /// secure payment → mark complete → approve).
  ///
  /// True for REQUESTS only. An employment job post has no payment step, the
  /// action bar's "Secure Service" button is request-gated, so accepting an
  /// applicant there would move the post to 'assigned' with no way to pay,
  /// complete or release it. The job owner gets the full applicant list, trust
  /// signals and messaging; hiring is concluded in conversation, not escrow.
  bool get canSelectProvider => post.type == PostType.request;
  final Function(String userId) onProviderSelected;
  final Future<void> Function(String applicantUserId, String applicantName,
      String applicantAvatarUrl) onChatWithApplicant;

  const _ApplicantsSection({
    required this.post,
    required this.isDark,
    required this.onProviderSelected,
    required this.onChatWithApplicant,
    this.overrideSelectedId,
  });

  @override
  State<_ApplicantsSection> createState() => _ApplicantsSectionState();
}

class _ApplicantsSectionState extends State<_ApplicantsSection> {
  String? _selecting;
  bool _chatLoading = false;

  /// Trust data for the WHOLE list in one request, resolved before any card
  /// paints. Same contract as ApplicationsScreen: the list is one comparison
  /// between N people, so it arrives as one thing rather than as N reveals at N
  /// different times.
  ///
  /// Only the FIRST warm gates the list. A later one (a realtime application
  /// arriving) runs behind the cards already on screen, re-gating would blank
  /// a list the owner is reading in order to reload data they already have.
  bool _warmSettled = false;

  @override
  void initState() {
    super.initState();
    _warm(gate: true);
  }

  @override
  void didUpdateWidget(covariant _ApplicantsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.post.applications.length != widget.post.applications.length) {
      _warm(gate: false);
    }
  }

  Future<void> _warm({required bool gate}) async {
    final ids = widget.post.applications.map((a) => a.applicantUserId).toList();
    if (ids.isEmpty) {
      if (mounted && !_warmSettled) setState(() => _warmSettled = true);
      return;
    }
    await ReputationService.warmAll(ids);
    if (!mounted || (_warmSettled && gate)) return;
    // Repaint either way: the gate lifts on the first pass, and on later passes
    // the strips re-read a cache that now has the new applicant in it.
    setState(() => _warmSettled = true);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.isDark;
    // Card colours now live inside ApplicantCard, this section only lays out
    // the header and the list.
    final textSecondary =
        isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary;

    // Use override (post-selection local state) if available; fallback to DB value.
    final effectiveSelectedId =
        widget.overrideSelectedId ?? widget.post.selectedProviderUserId;
    final anySelected = effectiveSelectedId != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Section header
        Row(
          children: [
            const _SectionHeader(title: 'Applicants'),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: AppTheme.primaryAccent.withValues(alpha: 0.12),
                borderRadius: AppRadius.pillAll,
              ),
              child: Text(
                '${widget.post.applications.length}',
                style: const TextStyle(
                  color: AppTheme.primaryAccent,
                  fontWeight: FontWeight.w600,
                  fontSize: 12,
                ),
              ),
            ),
            const Spacer(),
            // Navigate to dedicated Applications management screen.
            TextButton.icon(
              onPressed: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ApplicationsScreen(
                      postId: widget.post.id,
                      postTitle: widget.post.title,
                      authorUserId: context.read<AuthProvider>().currentUserId ?? '',
                    ),
                  ),
                );
              },
              icon: const Icon(AppIcons.expandFull, size: 13),
              label: const Text('Manage'),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // Empty state
        if (widget.post.applications.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'No offers yet. Check back later.',
              style: TextStyle(color: textSecondary, fontSize: 13),
            ),
          )
        else if (!_warmSettled)
          // Held for exactly as long as the one trust request takes. The cards
          // that follow are complete when they appear.
          ...List.generate(
            widget.post.applications.length.clamp(1, 3),
            (_) => _ApplicantCardSkeleton(isDark: isDark),
          )
        else
          // The SAME card the Applications screen renders. These two lists are
          // the same decision on two surfaces; keeping one widget is what stops
          // them drifting apart again (this one used to show no trust signals
          // at all, just a name and a timestamp).
          ...widget.post.applications.map((app) {
            final isSelected = app.applicantUserId == effectiveSelectedId;
            final isSelecting = _selecting == app.applicantUserId;
            final canSelect = widget.canSelectProvider &&
                !anySelected &&
                !isSelecting &&
                app.applicantUserId.isNotEmpty;

            return ApplicantCard(
              application: app,
              isSelected: isSelected,
              isAccepting: isSelecting,
              canAccept: canSelect,
              postTitle: widget.post.title,
              onMessage: () async {
                if (_chatLoading) return;
                setState(() => _chatLoading = true);
                try {
                  await widget.onChatWithApplicant(app.applicantUserId,
                      app.applicantName, app.applicantAvatarUrl);
                } finally {
                  if (mounted) setState(() => _chatLoading = false);
                }
              },
              onAccept: () async {
                final clientUserId =
                    context.read<AuthProvider>().currentUserId ?? '';
                if (clientUserId.isEmpty) return;
                // Captured before the await so the failure path never reaches
                // for a BuildContext across an async gap.
                final messenger = ScaffoldMessenger.of(context);
                setState(() => _selecting = app.applicantUserId);
                try {
                  await JobsService.selectProvider(
                    postId: widget.post.id,
                    providerId: app.applicantUserId,
                    clientUserId: clientUserId,
                  );
                  if (mounted) {
                    setState(() => _selecting = null);
                    widget.onProviderSelected(app.applicantUserId);
                  }
                } catch (e) {
                  debugPrint('[SelectProvider] UI caught error: $e');
                  if (mounted) {
                    setState(() => _selecting = null);
                    messenger.showSnackBar(
                      SnackBar(
                        content: Text(ErrorMapper.toMessage(e,
                            context: ErrorContext.selectProvider)),
                        backgroundColor: AppTheme.errorRed,
                        behavior: SnackBarBehavior.floating,
                        shape: RoundedRectangleBorder(
                            borderRadius: AppRadius.mdAll),
                      ),
                    );
                  }
                }
              },
            );
          }),
      ],
    );
  }
}

// ─── Job lifecycle status, moved unchanged from the old sheet ───────────────

class _JobStatusCard extends StatelessWidget {
  final JobCompletionStatus status;
  final bool isDark;
  // Role-aware wording: the CLIENT reviews/approves; the PROVIDER waits on them.
  final bool isAuthor;
  // Canonical post status, lets a resolved dispute (post 'completed') override a
  // stale job_completions='disputed' so this card agrees with the discover card.
  final String postStatus;

  const _JobStatusCard({
    required this.status,
    required this.isDark,
    required this.isAuthor,
    required this.postStatus,
  });

  @override
  Widget build(BuildContext context) {
    final bool resolved = postStatus == 'completed';
    final (label, icon, bg, fg) = switch (status.status) {
      'pending_approval' => (
          isAuthor ? 'Awaiting your review' : 'Awaiting client review',
          AppIcons.pending,
          AppTheme.warningOrange.withValues(alpha: 0.12),
          AppTheme.warningOrange,
        ),
      'approved' => (
          'Job completed, payment released',
          AppIcons.successFilled,
          AppTheme.successGreen.withValues(alpha: 0.12),
          AppTheme.successGreen,
        ),
      // A resolved dispute leaves the post 'completed'; don't keep showing
      // "admin reviewing" once the case is closed.
      'disputed' => resolved
          ? (
              'Dispute resolved, job completed',
              AppIcons.successFilled,
              AppTheme.successGreen.withValues(alpha: 0.12),
              AppTheme.successGreen,
            )
          : (
              'Dispute opened, admin reviewing',
              AppIcons.dispute,
              AppTheme.errorRed.withValues(alpha: 0.10),
              AppTheme.errorRed,
            ),
      _ => (
          'In progress',
          AppIcons.jobInProgress,
          AppTheme.primaryAccent.withValues(alpha: 0.10),
          AppTheme.primaryAccent,
        ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: AppRadius.lgAll,
        border: Border.all(color: fg.withValues(alpha: 0.30)),
      ),
      child: Row(
        children: [
          Icon(icon, color: fg, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: fg,
                fontWeight: FontWeight.w600,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The shape of an ApplicantCard while the list's single trust request is out.
///
/// Deliberately a whole-card placeholder rather than a name-now / trust-later
/// card: the point of the wait is that nothing on this list appears in pieces.
class _ApplicantCardSkeleton extends StatelessWidget {
  final bool isDark;

  const _ApplicantCardSkeleton({required this.isDark});

  @override
  Widget build(BuildContext context) {
    final base = (isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary)
        .withValues(alpha: 0.12);
    Widget bar(double w, double h) => Container(
          width: w,
          height: h,
          decoration: BoxDecoration(color: base, borderRadius: AppRadius.pillAll),
        );

    return SkeletonPulse(
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: isDark ? AppTheme.darkCard : AppTheme.lightCard,
          borderRadius: AppRadius.lgAll,
          border: Border.all(color: isDark ? AppTheme.darkBorder : AppTheme.lightBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(color: base, shape: BoxShape.circle),
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    bar(120, 13),
                    const SizedBox(height: 7),
                    bar(84, 11),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 14),
            Wrap(spacing: 8, children: [bar(92, 20), bar(76, 20), bar(84, 20)]),
            const SizedBox(height: 16),
            bar(double.infinity, 32),
          ],
        ),
      ),
    );
  }
}

// ─── Secure Service button, moved unchanged from the old sheet ──────────────

enum _SecureButtonState { loading, ready, paid }

class _SecureServiceButton extends StatefulWidget {
  final PostModel post;
  final String buyerUserId;

  /// Effective selected-provider ID (may be a local override not yet synced to
  /// post.selectedProviderUserId).
  final String? providerUserId;
  final bool isOffline;

  /// The job is finished, so it was paid for: start (and stay) at "Payment
  /// Secured" without asking the server behind a spinner first.
  final bool knownSecured;

  /// Called with the normalized 254XXXXXXXXX phone after preflight checks pass.
  final void Function(String normalizedPhone) onTap;

  const _SecureServiceButton({
    super.key,
    required this.post,
    required this.buyerUserId,
    required this.isOffline,
    required this.onTap,
    this.providerUserId,
    this.knownSecured = false,
  });

  @override
  State<_SecureServiceButton> createState() => _SecureServiceButtonState();
}

class _SecureServiceButtonState extends State<_SecureServiceButton> {
  _SecureButtonState _btnState = _SecureButtonState.loading;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    if (widget.knownSecured) {
      _btnState = _SecureButtonState.paid;
      return;
    }
    // The last answer (My posts warms it), so the button is right on the
    // first frame; asked again below in case it changed (a payment just made).
    final known = MpesaService.knownSecured(widget.post.id);
    if (known != null) {
      _btnState = known ? _SecureButtonState.paid : _SecureButtonState.ready;
    }
    _checkPaymentStatus();
  }

  // A transaction in any post-payment state means the service is already secured;
  // "Secure Service" must never reappear once payment has been made (Issue 5).
  // The set lives in MpesaService.securedStatuses.
  Future<void> _checkPaymentStatus() async {
    // 404 (no transaction yet) and failures answer false: show the button.
    final secured = await MpesaService.checkSecured(widget.post.id);
    if (!mounted) return;
    final next = secured ? _SecureButtonState.paid : _SecureButtonState.ready;
    if (next != _btnState) setState(() => _btnState = next);
  }

  Future<void> _handleTap() async {
    if (widget.isOffline) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Row(children: [
            Icon(AppIcons.offline, color: Colors.white, size: 18),
            SizedBox(width: 10),
            Flexible(child: Text("You're offline. Connect to proceed.")),
          ]),
          backgroundColor: AppTheme.warningOrange,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
        ),
      );
      return;
    }

    if (widget.buyerUserId.isEmpty) return;

    setState(() => _checking = true);
    try {
      // ── Precheck 1: buyer M-Pesa phone ───────────────────────────────────
      String? rawPhone = await UserProfileService.getMpesaPhone(widget.buyerUserId);
      if (!mounted) return;

      // Fallback: for phone-auth users the Firebase phone number is the same
      // M-Pesa number, use it when the Supabase profile hasn't been explicitly set.
      if ((rawPhone == null || rawPhone.isEmpty)) {
        final fbPhone = context.read<AuthProvider>().currentUser?.phoneNumber;
        if (fbPhone != null && fbPhone.isNotEmpty) {
          debugPrint('[SecureBtn] DB phone missing, falling back to Firebase phone');
          rawPhone = fbPhone;
        }
      }

      debugPrint('[SecureBtn] buyer raw="$rawPhone"');
      final normalizedPhone = rawPhone != null ? normalizeKenyanNumber(rawPhone) : null;
      debugPrint('[SecureBtn] buyer normalized="$normalizedPhone"');

      if (normalizedPhone == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(children: [
              Icon(AppIcons.device, color: Colors.white, size: 18),
              SizedBox(width: 10),
              Flexible(
                  child: Text(
                      'Add a valid M-Pesa number in Profile → Payments.')),
            ]),
            backgroundColor: AppTheme.warningOrange,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
            duration: const Duration(seconds: 4),
          ),
        );
        return;
      }

      // ── Precheck 2: selected provider still has an M-Pesa number ─────────
      final providerUserId =
          widget.providerUserId ?? widget.post.selectedProviderUserId;
      if (providerUserId != null && providerUserId.isNotEmpty) {
        // Whether they HAVE a number is all this check needs, another
        // person's number itself is no longer readable (migration 123).
        final providerHasPhone = await UserProfileService.hasMpesaPhone(providerUserId);
        if (!mounted) return;
        if (providerHasPhone == false) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Row(children: [
                Icon(AppIcons.warning, color: Colors.white, size: 18),
                SizedBox(width: 10),
                Flexible(
                  child: Text(
                    'The selected provider has not added their M-Pesa number yet. '
                    'Ask them to add it before you can pay.',
                  ),
                ),
              ]),
              backgroundColor: AppTheme.warningOrange,
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
              duration: const Duration(seconds: 5),
            ),
          );
          return;
        }
      }

      // ── Precheck 3: post is not already paid ─────────────────────────────
      // (pollPaymentStatus was already checked in initState; re-verify on tap
      //  in case the user tapped "Secure Service" twice or state is stale.)
      if (_btnState == _SecureButtonState.paid) return;

      // All checks passed, proceed to payment.
      widget.onTap(normalizedPhone);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Not known yet (first open of this job on this phone): hold the space,
    // never a spinner that turns into one of two different buttons.
    if (_btnState == _SecureButtonState.loading) {
      return const SizedBox(height: 52);
    }

    if (_btnState == _SecureButtonState.paid) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: AppTheme.successGreen.withValues(alpha: 0.1),
          borderRadius: AppRadius.mdAll,
          border: Border.all(color: AppTheme.successGreen.withValues(alpha: 0.4)),
        ),
        child: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(AppIcons.escrow, color: AppTheme.successGreen, size: 18),
            SizedBox(width: 8),
            Text(
              'Payment Secured',
              style: TextStyle(
                color: AppTheme.successGreen,
                fontWeight: FontWeight.w700,
                fontSize: 15,
              ),
            ),
          ],
        ),
      );
    }

    // No total on the button: a repeat job with this provider pays less than
    // 5%, and only the server knows that. The payment screen shows its quote.
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton.icon(
        style: ElevatedButton.styleFrom(
          backgroundColor: widget.isOffline
              ? AppTheme.successGreen.withValues(alpha: 0.55)
              : AppTheme.successGreen,
          foregroundColor: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: AppRadius.mdAll),
        ),
        onPressed: _checking ? null : _handleTap,
        icon: _checking
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
              )
            : Icon(widget.isOffline ? AppIcons.offline : AppIcons.escrow,
                size: 18),
        label: Text(
          widget.isOffline ? 'Secure Service (offline)' : 'Secure Service',
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}
