import 'package:flutter/material.dart';
import '../models/chat_person.dart';
import '../models/job_lifecycle.dart';
import '../services/chat_store.dart';
import '../services/jobs_service.dart';
import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/error_mapper.dart';
import '../utils/format_utils.dart';
import '../utils/one_at_a_time.dart';
import '../utils/time_utils.dart';
import '../widgets/fade_swap.dart';
import '../widgets/primitives.dart';
import '../widgets/release_step.dart';
import 'review_submission_screen.dart';

enum _DecisionState { idle, asking, approving, disputing, approved, disputed, error }

/// Client screen: review a completion request, then approve it (releases the
/// payment) or dispute it (freezes the payment).
///
/// Approving takes two taps, in place ([ReleaseStep]), and its outcome is shown
/// on this same page: the job, the amount and the answer stay together.
class ApproveOrDisputeScreen extends StatefulWidget {
  final String postId;
  final String clientUserId;

  /// Optional initial values, used only as placeholders while the screen loads
  /// its own data from GET /jobs/:postId/lifecycle. The screen is SELF-LOADING:
  /// callers (especially notification routing) only need [postId] + [clientUserId],
  /// so navigation never depends on direct Supabase reads / RLS.
  final String? postTitle;
  final String? providerNote;
  final double? amount;

  const ApproveOrDisputeScreen({
    super.key,
    required this.postId,
    required this.clientUserId,
    this.postTitle,
    this.providerNote,
    this.amount,
    @visibleForTesting this.loadJob = JobsService.getLifecycle,
    @visibleForTesting this.approveJob = JobsService.approve,
  });

  final Future<JobLifecycle> Function(
      {required String postId, required String userId}) loadJob;
  final Future<void> Function(
      {required String postId, required String clientUserId}) approveJob;

  @override
  State<ApproveOrDisputeScreen> createState() => _ApproveOrDisputeScreenState();
}

class _ApproveOrDisputeScreenState extends State<ApproveOrDisputeScreen> {
  _DecisionState _state = _DecisionState.idle;
  String? _errorMessage;
  final _disputeReasonController = TextEditingController();

  // Approval details loaded from the backend lifecycle endpoint (single source
  // of truth). No direct table reads — failures stay inside this screen.
  bool _loading = true;
  bool _loadFailed = false;
  String _title = '';
  String? _providerNote;
  double _amount = 0;

  /// What approving sends, and to whom.
  double _left = 0;
  String? _provider;

  /// It was already approved when this screen opened: by the customer earlier,
  /// or on its own when the review time ended. An old notification leads here.
  bool _alreadyApproved = false;

  /// When this approves itself if the client does nothing; null for
  /// completions that predate the review window (they wait for the client).
  DateTime? _autoApproveAt;

  @override
  void initState() {
    super.initState();
    _title = widget.postTitle ?? '';
    _providerNote = widget.providerNote;
    _amount = widget.amount ?? 0;
    _left = _amount;
    _loadDetails();
  }

  Future<void> _loadDetails() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final JobLifecycle lc = await widget.loadJob(
        postId: widget.postId,
        userId: widget.clientUserId,
      );
      final provider = await _nameOf(lc.post.selectedProviderId);
      if (!mounted) return;
      setState(() {
        _title = lc.post.title;
        _amount = lc.payment?.amount ?? 0;
        _left = lc.leftToRelease;
        _provider = provider;
        if (lc.completion?.status == 'approved') {
          _alreadyApproved = true;
          _state = _DecisionState.approved;
        }
        _providerNote = lc.completion?.providerNote;
        _autoApproveAt =
            lc.completion?.status == 'pending_approval' ? lc.completion?.autoApproveAt : null;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  @override
  void dispose() {
    _disputeReasonController.dispose();
    super.dispose();
  }

  /// The provider as this phone already knows them, from the chat about the
  /// job. Nothing is fetched for it: a name that arrived late would change the
  /// question while it is being read.
  Future<String?> _nameOf(String? providerId) async {
    if (providerId == null || providerId.isEmpty) return null;
    try {
      final person = await ChatStore.instance.person(widget.clientUserId, providerId);
      return ChatPeople.knownOrNull(person?.name);
    } catch (_) {
      return null;
    }
  }

  void _ask() => setState(() {
        _state = _DecisionState.asking;
        _errorMessage = null;
      });

  void _notYet() => setState(() => _state = _DecisionState.idle);

  Future<void> _approve() => OneAtATime.run('approve:${widget.postId}', _approveOnce);

  Future<void> _approveOnce() async {
    setState(() {
      _state = _DecisionState.approving;
      _errorMessage = null;
    });
    try {
      await widget.approveJob(
        postId: widget.postId,
        clientUserId: widget.clientUserId,
      );
      if (mounted) setState(() => _state = _DecisionState.approved);
    } catch (e) {
      // An error here is not proof that nothing happened: the answer can be
      // lost after the server has approved. Ask what is true before telling
      // someone their money did not go.
      final approved = await _isApproved();
      if (!mounted) return;
      setState(() {
        if (approved) {
          _state = _DecisionState.approved;
          return;
        }
        _state = _DecisionState.error;
        _errorMessage = e is JobsException
            ? ErrorMapper.toMessage(e)
            : 'Something went wrong. Please try again.';
      });
    }
  }

  Future<bool> _isApproved() async {
    try {
      final lc = await widget.loadJob(
        postId: widget.postId,
        userId: widget.clientUserId,
      );
      return lc.completion?.status == 'approved';
    } catch (_) {
      return false;
    }
  }

  Future<void> _dispute() async {
    final reason = _disputeReasonController.text.trim();
    if (reason.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('Please describe the reason for your dispute.'),
          backgroundColor: AppTheme.warningOrange,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    setState(() {
      _state = _DecisionState.disputing;
      _errorMessage = null;
    });

    try {
      await JobsService.dispute(
        postId: widget.postId,
        clientUserId: widget.clientUserId,
        reason: reason,
      );
      if (mounted) setState(() => _state = _DecisionState.disputed);
    } on JobsException catch (e) {
      if (mounted) setState(() {
        _state = _DecisionState.error;
        _errorMessage = ErrorMapper.toMessage(e);
      });
    } catch (_) {
      if (mounted) setState(() {
        _state = _DecisionState.error;
        _errorMessage = 'Failed to open dispute. Please try again.';
      });
    }
  }

  void _showDisputeSheet() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final card = isDark ? AppTheme.darkCard : Colors.white;
    final textPrimary = AppColors.of(context).contentPrimary;
    final textSecondary = isDark ? Colors.white54 : Colors.black54;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: card,
      shape: const RoundedRectangleBorder(
        borderRadius: AppRadius.sheetTop,
      ),
      builder: (_) => Padding(
        padding: EdgeInsets.only(
          left: 20, right: 20, top: 20,
          bottom: MediaQuery.of(context).viewInsets.bottom + 20,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SheetHandle(margin: EdgeInsets.zero),
            const SizedBox(height: 20),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: AppColors.of(context).criticalSubtle,
                    borderRadius: AppRadius.mdAll,
                  ),
                  child: Icon(AppIcons.report,
                      color: AppColors.of(context).criticalText, size: 20),
                ),
                const SizedBox(width: 12),
                Text('Open a Dispute',
                    style: TextStyle(
                        color: textPrimary,
                        fontWeight: FontWeight.w700,
                        fontSize: 18)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Describe why you\'re disputing this completion. Funds will be frozen pending admin review.',
              style: TextStyle(color: textSecondary, fontSize: 13, height: 1.4),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _disputeReasonController,
              maxLines: 4,
              maxLength: 1000,
              autofocus: true,
              style: TextStyle(color: textPrimary, fontSize: 14),
              decoration: InputDecoration(
                hintText:
                    'e.g. The provider did not deliver what was agreed upon. Specifically…',
                hintStyle: TextStyle(color: textSecondary, fontSize: 13),
                filled: true,
                fillColor: isDark
                    ? Colors.white.withOpacity(0.06)
                    : AppColors.of(context).surfaceSunken,
                border: OutlineInputBorder(
                  borderRadius: AppRadius.mdAll,
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.all(14),
                counterStyle: TextStyle(color: textSecondary, fontSize: 11),
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: FilledButton.icon(
                onPressed: () {
                  Navigator.pop(context);
                  _dispute();
                },
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.of(context).criticalFill,
                  shape: RoundedRectangleBorder(
                      borderRadius: AppRadius.mdAll),
                ),
                icon: const Icon(AppIcons.report, size: 18),
                label: const Text('Submit Dispute',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? AppTheme.darkBackground : AppTheme.lightBackground;
    final card = isDark ? AppTheme.darkCard : Colors.white;
    final textPrimary = AppColors.of(context).contentPrimary;
    final textSecondary = isDark ? Colors.white54 : Colors.black54;

    return PopScope(
      // Back answers an open question with "not yet", as it would a dialog.
      canPop: _state != _DecisionState.asking,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _state == _DecisionState.asking) _notYet();
      },
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          elevation: 0,
          leading: IconButton(
            icon: Icon(AppIcons.back, color: textPrimary, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
          title: Text('Review Completion',
              style: TextStyle(
                  color: textPrimary, fontWeight: FontWeight.w700, fontSize: 18)),
        ),
        body: _buildBody(
            isDark: isDark,
            bg: bg,
            card: card,
            textPrimary: textPrimary,
            textSecondary: textSecondary),
      ),
    );
  }

  Widget _buildBody({
    required bool isDark,
    required Color bg,
    required Color card,
    required Color textPrimary,
    required Color textSecondary,
  }) {
    // Initial self-load gates. Failure stays inside the approval flow — it never
    // routes to Messages or Notifications.
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text('Loading approval details...',
                style: TextStyle(color: textSecondary, fontSize: 14)),
          ],
        ),
      );
    }

    if (_loadFailed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.error, color: AppTheme.errorRed, size: 48),
              const SizedBox(height: 12),
              Text('Unable to load approval details',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: textPrimary, fontWeight: FontWeight.w700, fontSize: 16)),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: _loadDetails,
                icon: const Icon(AppIcons.refresh, size: 18),
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }

    if (_state == _DecisionState.disputed) {
      return _OutcomeView(
        icon: AppIcons.verified,
        iconColor: AppTheme.warningOrange,
        title: 'Dispute Submitted',
        subtitle:
            'Your dispute is under review. Funds are frozen. Admin will respond within 24-48 hours.',
        buttonLabel: 'Done',
        textPrimary: textPrimary,
        onPressed: () => Navigator.pop(context, 'disputed'),
      );
    }

    final approved = _state == _DecisionState.approved;
    final isInFlight = _state == _DecisionState.approving ||
        _state == _DecisionState.disputing;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Job info card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
                color: card, borderRadius: AppRadius.lgAll),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppTheme.primaryAccent.withOpacity(0.12),
                        borderRadius: AppRadius.mdAll,
                      ),
                      child: Icon(AppIcons.profession,
                          color: AppTheme.primaryAccent, size: 22),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_title.isEmpty ? 'Job' : _title,
                              style: TextStyle(
                                  color: textPrimary,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 15),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis),
                          const SizedBox(height: 2),
                          Text(
                            '${formatPriceDisplay(_amount)} · ${approved ? 'Approved' : 'Payment Protected'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: AppTheme.primaryAccent,
                                fontWeight: FontWeight.w600,
                                fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (_providerNote != null && _providerNote!.isNotEmpty) ...[
                  const SizedBox(height: AppSpace.xl),
                  Text('Provider Note',
                      style: TextStyle(
                          color: textSecondary,
                          fontSize: 12,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text(_providerNote!,
                      style: TextStyle(
                          color: textPrimary, fontSize: 14, height: 1.4)),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),

          // Escrow info
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppTheme.primaryAccent.withOpacity(0.07),
              borderRadius: AppRadius.mdAll,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(AppIcons.escrow,
                    color: AppTheme.primaryAccent, size: 16),
                const SizedBox(width: 8),
                Expanded(
                  // Both are laid out, so the page does not move when one
                  // takes the other's place.
                  child: Stack(
                    children: [
                      _note(
                        shown: !approved,
                        color: textSecondary,
                        'Your payment is held safely by Help24. Approving releases it to the provider. Disputing freezes it while our team reviews.'
                        '${_autoApproveAt == null ? '' : ' If you do neither, it approves automatically ${formatUpcomingStamp(context, _autoApproveAt!)}.'}',
                      ),
                      _note(
                        shown: approved,
                        color: textSecondary,
                        _alreadyApproved
                            ? 'This job is already approved, so there is nothing left to decide here.'
                            : 'You approved this job. M-Pesa sends the provider a message when the money arrives. A review helps others hire with confidence.',
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),

          if (_state == _DecisionState.error && _errorMessage != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.of(context).criticalSubtle,
                borderRadius: AppRadius.mdAll,
              ),
              child: Row(children: [
                Icon(AppIcons.error,
                    color: AppColors.of(context).criticalText, size: 16),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(_errorMessage!,
                        style: TextStyle(
                            color: AppColors.of(context).criticalText,
                            fontSize: 13))),
              ]),
            ),
          ],

          const SizedBox(height: AppSpace.md),

          IgnorePointer(
            // A dispute being sent is not the moment to release.
            ignoring: _state == _DecisionState.disputing,
            child: ReleaseStep(
              phase: switch (_state) {
                _DecisionState.asking => ReleasePhase.asking,
                _DecisionState.approving => ReleasePhase.releasing,
                _DecisionState.approved => ReleasePhase.released,
                _ => ReleasePhase.idle,
              },
              amount: _left,
              provider: _provider,
              partSent: _left < _amount,
              already: _alreadyApproved,
              onAsk: _ask,
              onNotYet: _notYet,
              onRelease: _approve,
            ),
          ),
          const SizedBox(height: 12),

          // What comes next takes the dispute button's place.
          SizedBox(
            height: 54,
            child: FadeSwap(
              subject: approved,
              child: approved
                  ? _afterRelease()
                  : _disputeButton(enabled: !isInFlight),
            ),
          ),
          const SizedBox(height: 40),
        ],
      ),
    );
  }

  Widget _note(String text, {required bool shown, required Color color}) =>
      AnimatedOpacity(
        opacity: shown ? 1 : 0,
        duration: shown ? AppMotion.transition : AppMotion.state,
        curve: shown ? const Interval(0.4, 1) : Curves.easeOut,
        child: Text(text,
            style: TextStyle(color: color, fontSize: 12, height: 1.4)),
      );

  Widget _afterRelease() => SizedBox.expand(
        key: const ValueKey('after-release'),
        child: _alreadyApproved
            ? OutlinedButton(
                onPressed: () => Navigator.pop(context, 'approved'),
                child: const Text('Done'),
              )
            : FilledButton(
                onPressed: () {
                  Navigator.of(context).pushReplacement(MaterialPageRoute(
                    builder: (_) => ReviewSubmissionScreen(
                      postId: widget.postId,
                      clientUserId: widget.clientUserId,
                      postTitle: _title.isEmpty ? null : _title,
                    ),
                  ));
                },
                child: const Text('Leave a review'),
              ),
      );

  Widget _disputeButton({required bool enabled}) => SizedBox.expand(
        key: const ValueKey('dispute'),
        child: OutlinedButton.icon(
          onPressed: enabled ? _showDisputeSheet : null,
          style: OutlinedButton.styleFrom(
            side: BorderSide(
                color: AppColors.of(context).criticalFill.withValues(alpha: 0.6)),
            shape: RoundedRectangleBorder(
                borderRadius: AppRadius.mdAll),
          ),
          icon: _state == _DecisionState.disputing
              ? SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.of(context).criticalText))
              : Icon(AppIcons.report,
                  size: 20, color: AppColors.of(context).criticalText),
          label: Text(
            _state == _DecisionState.disputing
                ? 'Submitting Dispute…'
                : 'Open Dispute',
            style: TextStyle(
                color: AppColors.of(context).criticalText,
                fontWeight: FontWeight.w600,
                fontSize: 15),
          ),
        ),
      );
}

class _OutcomeView extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final String buttonLabel;
  final Color textPrimary;
  final VoidCallback onPressed;

  const _OutcomeView({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.buttonLabel,
    required this.textPrimary,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: iconColor.withOpacity(0.12),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: iconColor, size: 56),
            ),
            const SizedBox(height: 24),
            Text(title,
                style: TextStyle(
                    color: textPrimary,
                    fontWeight: FontWeight.w800,
                    fontSize: 22)),
            const SizedBox(height: 12),
            Text(subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: textPrimary.withOpacity(0.6),
                    fontSize: 14,
                    height: 1.5)),
            const SizedBox(height: 32),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: FilledButton(
                onPressed: onPressed,
                style: FilledButton.styleFrom(
                  backgroundColor: iconColor,
                  shape: RoundedRectangleBorder(
                      borderRadius: AppRadius.mdAll),
                ),
                child: Text(buttonLabel,
                    style: const TextStyle(
                        fontWeight: FontWeight.w700, fontSize: 15)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
