import 'package:flutter/material.dart';

import '../services/hire_again_service.dart';
import '../services/post_service.dart';
import '../services/saved_service.dart';
import '../theme/app_icons.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../utils/action_feedback.dart';
import '../utils/error_mapper.dart';
import '../utils/format_utils.dart';
import '../utils/avatar_images.dart';
import '../utils/time_utils.dart';
import '../widgets/loading_empty_offline.dart';
import '../widgets/post_flows.dart';
import 'hire_again_screen.dart';
import 'post_detail_screen.dart';
import 'provider_profile_screen.dart';

/// Activity → Providers: the customer's people.
///
/// First everyone they finished a paid job with, most recent first, with the
/// last job and its price and a one-tap Hire again. Then the providers they
/// saved but have not hired yet. This is the in-app version of the fundi's
/// number saved in a phone: the place to start the next job, so starting it
/// on WhatsApp is not the quicker option. Served by GET /jobs/my-providers.
class MyProvidersScreen extends StatefulWidget {
  final String userId;
  const MyProvidersScreen({super.key, required this.userId});

  @override
  State<MyProvidersScreen> createState() => _MyProvidersScreenState();
}

class _MyProvidersScreenState extends State<MyProvidersScreen> {
  MyProviders? _data;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
    // Saving or unsaving a provider anywhere changes this list.
    SavedService.instance.addListener(_onSavedChanged);
  }

  @override
  void dispose() {
    SavedService.instance.removeListener(_onSavedChanged);
    super.dispose();
  }

  void _onSavedChanged() {
    if (mounted) _load();
  }

  Future<void> _load() async {
    try {
      final data = await HireAgainService.myProviders(userId: widget.userId);
      if (!mounted) return;
      setState(() {
        _data = data;
        _failed = false;
      });
    } catch (e) {
      debugPrint('[MY_PROVIDERS] load failed: $e');
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _open(Widget screen) async {
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => screen));
    if (mounted) _load();
  }

  /// Your own name for a provider. Private to you; their real name still
  /// shows on every row and everywhere else in the app.
  Future<void> _rename(MyProvider p) async {
    final label = await showDialog<String>(
      context: context,
      builder: (_) => _LabelDialog(provider: p),
    );
    if (label == null || !mounted) return; // cancelled
    try {
      await HireAgainService.setLabel(userId: widget.userId, providerId: p.providerId, label: label);
      if (!mounted) return;
      ActionFeedback.success(context, label.trim().isEmpty ? 'Name removed.' : 'Saved. Only you see this name.');
      _load();
    } on HireAgainException catch (e) {
      if (!mounted) return;
      final authored = e.userMessage;
      if (authored != null) {
        ActionFeedback.info(context, authored);
      } else {
        ActionFeedback.failure(context, e, context_: ErrorContext.save);
      }
    }
  }

  /// The form, then the job it made; refreshed when the person is back here.
  Future<void> _hireAgain(String providerId) async {
    await openHireAgain(context, providerId: providerId);
    if (mounted) _load();
  }

  Future<void> _openPending(String postId) async {
    final post = await PostService.getPostById(postId).catchError((Object _) => null);
    if (post == null || !mounted) return;
    await _open(PostDetailScreen(post: post));
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    final body = ReconnectListener(
      onReconnect: _load,
      child: data == null
          ? (_failed
              ? EmptyStateView(
                  icon: AppIcons.warning,
                  title: "We couldn't load your providers",
                  subtitle: 'Check your connection and try again.',
                  actions: [TextButton(onPressed: _load, child: const Text('Try again'))],
                )
              : const Center(child: CircularProgressIndicator()))
          : data.isEmpty
              ? const EmptyStateView(
                  icon: AppIcons.provider,
                  title: 'Your providers will be here',
                  subtitle: 'Everyone you finish a paid job with, and anyone you save, '
                      'is kept here, so hiring them again takes one tap.',
                )
              : _list(data),
    );
    return body;
  }

  Widget _list(MyProviders data) {
    final c = AppColors.of(context);
    final header = TextStyle(color: c.contentSecondary, fontSize: 13, fontWeight: FontWeight.w600);
    return RefreshIndicator(
      onRefresh: _load,
      color: AppTheme.primaryAccent,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.sm, AppSpace.gutter, AppSpace.fabClearance),
        children: [
          if (data.hired.isNotEmpty) ...[
            Text('Hired before', style: header),
            const SizedBox(height: AppSpace.sm),
            for (final p in data.hired) _HiredRow(
              provider: p,
              onRename: () => _rename(p),
              onOpen: () => _open(ProviderProfileScreen(providerId: p.providerId, initialName: p.name, initialAvatarUrl: p.avatarUrl, initialProfession: p.profession)),
              onHireAgain: () => p.pendingPostId != null
                  ? _openPending(p.pendingPostId!)
                  : _hireAgain(p.providerId),
            ),
            const SizedBox(height: AppSpace.xl),
          ],
          if (data.saved.isNotEmpty) ...[
            Text('Saved', style: header),
            const SizedBox(height: AppSpace.sm),
            for (final p in data.saved) _SavedRow(
              provider: p,
              onRename: () => _rename(p),
              userId: widget.userId,
              onOpen: () => _open(ProviderProfileScreen(providerId: p.providerId, initialName: p.name, initialAvatarUrl: p.avatarUrl, initialProfession: p.profession)),
            ),
          ],
        ],
      ),
    );
  }
}

/// Avatar, name and profession: the same head on both kinds of row.
///
/// With a private label, the label is the first line and the REAL name is
/// always the second ("Kamau, fundi wa maji" / "Kamau Njoroge · Plumber"):
/// beside, never instead, so nobody is confused about who someone is.
class _Who extends StatelessWidget {
  final MyProvider provider;
  final VoidCallback onRename;
  final Widget? below;
  const _Who({required this.provider, required this.onRename, this.below});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final avatar = provider.avatarUrl;
    final label = provider.label;
    final second = [
      if (label != null) provider.displayName,
      if (provider.profession != null) provider.profession!,
    ].join(' · ');
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 22,
          backgroundColor: AppTheme.primaryAccent.withValues(alpha: 0.15),
          backgroundImage: avatar != null ? avatarImageProvider(context, avatar, size: 44) : null,
          child: avatar == null
              ? Text(provider.displayName[0].toUpperCase(),
                  style: const TextStyle(color: AppTheme.primaryAccent, fontWeight: FontWeight.w700))
              : null,
        ),
        const SizedBox(width: AppSpace.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label ?? provider.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.contentPrimary, fontSize: 15, fontWeight: FontWeight.w600)),
              if (second.isNotEmpty)
                Text(second,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.contentSecondary, fontSize: 13)),
              if (below != null) ...[const SizedBox(height: AppSpace.xs), below!],
            ],
          ),
        ),
        // Renaming is rare (owner, 2026-12-05): a small, quiet pencil at the
        // far right. No long-press: hidden gestures are not how this app asks
        // for anything (owner, same day).
        Semantics(
          button: true,
          label: label == null ? 'Add your own name for them' : 'Change your name for them',
          child: InkResponse(
            onTap: onRename,
            radius: 18,
            child: Padding(
              padding: const EdgeInsets.all(AppSpace.xs),
              child: Icon(AppIcons.edit, size: 14, color: c.contentTertiary),
            ),
          ),
        ),
      ],
    );
  }
}

/// "Your name for them": private, short, and clearable.
class _LabelDialog extends StatefulWidget {
  final MyProvider provider;
  const _LabelDialog({required this.provider});

  @override
  State<_LabelDialog> createState() => _LabelDialogState();
}

class _LabelDialogState extends State<_LabelDialog> {
  late final TextEditingController _text = TextEditingController(text: widget.provider.label ?? '');

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final hasLabel = widget.provider.label != null;
    return AlertDialog(
      title: const Text('Your name for them'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Only you see this. ${widget.provider.displayName} still shows under it, '
            'and everywhere else in Help24.',
            style: TextStyle(color: c.contentSecondary, fontSize: 13.5, height: 1.45),
          ),
          const SizedBox(height: AppSpace.md),
          TextField(
            controller: _text,
            autofocus: true,
            maxLength: 60,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(hintText: 'For example: Kamau, fundi wa maji'),
          ),
        ],
      ),
      actions: [
        if (hasLabel)
          TextButton(onPressed: () => Navigator.pop(context, ''), child: const Text('Remove')),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          onPressed: () => Navigator.pop(context, _text.text.trim()),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _HiredRow extends StatelessWidget {
  final MyProvider provider;
  final VoidCallback onOpen;
  final VoidCallback onHireAgain;
  final VoidCallback onRename;
  const _HiredRow({required this.provider, required this.onOpen, required this.onHireAgain, required this.onRename});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final at = provider.lastJobAt;
    final amount = provider.lastJobAmount;
    final last = [
      if (provider.lastJobTitle != null) provider.lastJobTitle!,
      if (amount != null) formatPriceDisplay(amount.toDouble()),
      if (at != null) formatRelativeTime(at),
    ].join(' · ');
    final times = provider.jobsTogether == 1 ? 'Hired once' : 'Hired ${provider.jobsTogether} times';
    final waiting = provider.pendingPostId != null;
    return InkWell(
      onTap: onOpen,
      borderRadius: AppRadius.lgAll,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpace.md),
        child: _Who(
          provider: provider,
          onRename: onRename,
          below: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('$times. Last: $last',
                  style: TextStyle(color: c.contentTertiary, fontSize: 12.5, height: 1.4)),
              const SizedBox(height: AppSpace.sm),
              SizedBox(
                height: 36,
                child: waiting
                    ? OutlinedButton(onPressed: onHireAgain, child: const Text('Request sent'))
                    : FilledButton(onPressed: onHireAgain, child: const Text('Hire again')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SavedRow extends StatelessWidget {
  final MyProvider provider;
  final String userId;
  final VoidCallback onOpen;
  final VoidCallback onRename;
  const _SavedRow({required this.provider, required this.userId, required this.onOpen, required this.onRename});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onOpen,
      borderRadius: AppRadius.lgAll,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpace.md),
        child: Row(
          children: [
            Expanded(child: _Who(provider: provider, onRename: onRename)),
            IconButton(
              tooltip: 'Message',
              icon: const Icon(AppIcons.chat, color: AppTheme.primaryAccent, size: 20),
              onPressed: () => openChatWithUser(
                context,
                '',
                provider.providerId,
                otherUserName: provider.name ?? '',
                otherUserAvatar: provider.avatarUrl ?? '',
              ),
            ),
            IconButton(
              tooltip: 'Remove from saved',
              icon: const Icon(AppIcons.savedActive, color: AppTheme.primaryAccent, size: 22),
              onPressed: () => SavedService.instance.toggleProvider(userId, provider.providerId),
            ),
          ],
        ),
      ),
    );
  }
}
