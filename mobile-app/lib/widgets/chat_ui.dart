import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/chat_presentation.dart';
import '../models/post_model.dart';
import '../services/chat_service_supabase.dart';
import 'primitives.dart';
import '../theme/app_icons.dart';
import '../theme/tokens.dart';
import '../utils/time_utils.dart';
import 'chat/lifted_message.dart';
import 'job_status_card.dart';

// =============================================================================
// Chat UI kit — conversation command menu, job status sheet, in-conversation
// search, the message long-press context menu and message info.
//
// Everything here is presentation-only: data flows in via parameters and out
// via callbacks, so messaging behavior (realtime, delivery, deletion rules)
// stays owned by ChatScreen and the services. Colour comes from the token
// layer; nothing here branches on brightness.
// =============================================================================

/// Actions offered by the conversation three-dot menu.
enum ChatMenuAction { viewPost, jobStatus, search, mute, clear, report }

/// Whitespace between groups of popup-menu items — where a PopupMenuDivider
/// would draw a line. Help24 separates groups with space, never with a rule.
class _MenuGap<T> extends PopupMenuEntry<T> {
  const _MenuGap();

  @override
  double get height => AppSpace.sm;

  @override
  bool represents(T? value) => false;

  @override
  State<_MenuGap<T>> createState() => _MenuGapState<T>();
}

class _MenuGapState<T> extends State<_MenuGap<T>> {
  @override
  Widget build(BuildContext context) => const SizedBox(height: AppSpace.sm);
}

/// Builds the three-dot menu entries. Contextual actions (post, job) appear
/// only when the chat is scoped to a post — no dead items, no clutter.
List<PopupMenuEntry<ChatMenuAction>> buildChatMenuItems(
  BuildContext context, {
  required bool hasPost,
  required bool isMuted,
}) {
  final c = AppColors.of(context);
  return [
    if (hasPost) ...[
      _menuItem(context, ChatMenuAction.viewPost,
          icon: AppIcons.fileDocument, label: 'View post'),
      _menuItem(context, ChatMenuAction.jobStatus,
          icon: AppIcons.receipt, label: 'Job status'),
    ],
    _menuItem(context, ChatMenuAction.search,
        icon: AppIcons.search, label: 'Search conversation'),
    _menuItem(
      context,
      ChatMenuAction.mute,
      icon: isMuted ? AppIcons.unmute : AppIcons.mute,
      label: isMuted ? 'Unmute notifications' : 'Mute notifications',
    ),
    const _MenuGap<ChatMenuAction>(),
    _menuItem(context, ChatMenuAction.clear,
        icon: AppIcons.clearChat,
        label: 'Clear conversation',
        color: c.criticalText),
    _menuItem(context, ChatMenuAction.report,
        icon: AppIcons.report, label: 'Report user', color: c.criticalText),
  ];
}

PopupMenuItem<ChatMenuAction> _menuItem(
  BuildContext context,
  ChatMenuAction action, {
  required IconData icon,
  required String label,
  Color? color,
}) {
  final c = AppColors.of(context);
  return PopupMenuItem<ChatMenuAction>(
    value: action,
    height: ChatGeometry.minTouch,
    child: Row(
      children: [
        Icon(icon, size: 20, color: color ?? c.contentSecondary),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            label,
            style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: color ?? c.contentPrimary),
          ),
        ),
      ],
    ),
  );
}

// ── Job status sheet ─────────────────────────────────────────────────────────

/// Dedicated job-tracking surface, opened from the three-dot menu. Reuses the
/// production [JobStatusCard] (same states, same actions, same lifecycle
/// link), presented like tracking details instead of consuming chat space.
class JobStatusSheet extends StatelessWidget {
  final String postId;
  final String currentUserId;
  final String? postTitle;

  const JobStatusSheet({
    super.key,
    required this.postId,
    required this.currentUserId,
    this.postTitle,
  });

  static Future<void> show(
    BuildContext context, {
    required String postId,
    required String currentUserId,
    String? postTitle,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => JobStatusSheet(
        postId: postId,
        currentUserId: currentUserId,
        postTitle: postTitle,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final maxH = MediaQuery.of(context).size.height * 0.82;

    return Container(
      constraints: BoxConstraints(maxHeight: maxH),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.sheetTop,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SheetHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 8, 12),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: c.accentSubtle,
                      borderRadius: AppRadius.mdAll,
                    ),
                    child:
                        Icon(AppIcons.receipt, size: 20, color: c.accentText),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Job status',
                          style:
                              Theme.of(context).textTheme.titleLarge?.copyWith(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w700,
                                  ),
                        ),
                        if (postTitle != null && postTitle!.isNotEmpty)
                          Text(
                            postTitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12, color: c.contentTertiary),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(AppIcons.close, size: 22),
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(4, 10, 4, 16),
                child: JobStatusCard(
                  postId: postId,
                  currentUserId: currentUserId,
                  emptyPlaceholder: const _EmptyJobState(),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyJobState extends StatelessWidget {
  const _EmptyJobState();

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 36, 32, 28),
      child: Column(
        children: [
          Icon(AppIcons.pending, size: 40, color: c.contentTertiary),
          const SizedBox(height: 14),
          Text(
            'No active job yet',
            style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: c.contentSecondary),
          ),
          const SizedBox(height: 6),
          Text(
            'Job tracking starts once a provider is selected for this post. '
            'Payment protection, completion and payout will appear here.',
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: 12.5, height: 1.5, color: c.contentTertiary),
          ),
        ],
      ),
    );
  }
}

// The chat sheets' drag handle used to be defined here, and four surfaces
// imported it from a file about chat. It is `SheetHandle` in primitives.dart
// now — the same widget the other fourteen sheets were hand-rolling.

// ── Conversation search ──────────────────────────────────────────────────────

/// Full-height search sheet over one conversation. Queries the server
/// (case-insensitive, tombstones excluded) with a debounce; results the chat
/// screen has locally hidden are filtered out via [isVisible].
class ConversationSearchSheet extends StatefulWidget {
  final String chatId;
  final String currentUserId;
  final String partnerName;
  final bool Function(Message) isVisible;

  /// Called AFTER the sheet closes when the user taps a result.
  final void Function(Message message)? onResultTap;

  const ConversationSearchSheet({
    super.key,
    required this.chatId,
    required this.currentUserId,
    required this.partnerName,
    required this.isVisible,
    this.onResultTap,
  });

  static Future<void> show(
    BuildContext context, {
    required String chatId,
    required String currentUserId,
    required String partnerName,
    required bool Function(Message) isVisible,
    void Function(Message message)? onResultTap,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => ConversationSearchSheet(
        chatId: chatId,
        currentUserId: currentUserId,
        partnerName: partnerName,
        isVisible: isVisible,
        onResultTap: onResultTap,
      ),
    );
  }

  @override
  State<ConversationSearchSheet> createState() =>
      _ConversationSearchSheetState();
}

class _ConversationSearchSheetState extends State<ConversationSearchSheet> {
  final _controller = TextEditingController();
  Timer? _debounce;
  List<Message> _results = const [];
  bool _searching = false;
  String _lastQuery = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    final q = value.trim();
    if (q.isEmpty) {
      setState(() {
        _results = const [];
        _searching = false;
        _lastQuery = '';
      });
      return;
    }
    setState(() => _searching = true);
    _debounce = Timer(const Duration(milliseconds: 350), () async {
      final results = await ChatServiceSupabase.searchMessages(
        widget.chatId,
        widget.currentUserId,
        q,
      );
      if (!mounted) return;
      setState(() {
        _results = results.where(widget.isVisible).toList();
        _searching = false;
        _lastQuery = q;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final height = MediaQuery.of(context).size.height * 0.88;

    return Padding(
      // Keep the sheet above the keyboard.
      padding:
          EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: Container(
        height: height,
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: AppRadius.sheetTop,
        ),
        child: Column(
          children: [
            const SheetHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
              child: TextField(
                controller: _controller,
                autofocus: true,
                onChanged: _onQueryChanged,
                textInputAction: TextInputAction.search,
                style: const TextStyle(fontSize: 15),
                decoration: InputDecoration(
                  hintText: 'Search this conversation…',
                  hintStyle: TextStyle(color: c.contentTertiary, fontSize: 15),
                  prefixIcon:
                      Icon(AppIcons.search, size: 21, color: c.contentTertiary),
                  suffixIcon: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _controller,
                    builder: (_, value, __) => value.text.isEmpty
                        ? const SizedBox.shrink()
                        : IconButton(
                            icon: Icon(AppIcons.close,
                                size: 19, color: c.contentTertiary),
                            tooltip: 'Clear search',
                            onPressed: () {
                              _controller.clear();
                              _onQueryChanged('');
                            },
                          ),
                  ),
                  isDense: true,
                  filled: true,
                  fillColor: c.surfaceSunken,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(
                    borderRadius: AppRadius.mdAll,
                    borderSide: BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: AppRadius.mdAll,
                    borderSide: BorderSide(color: c.borderHairline, width: 0.5),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: AppRadius.mdAll,
                    borderSide: BorderSide(color: c.accentText, width: 1.2),
                  ),
                ),
              ),
            ),
            const SizedBox(height: AppSpace.sm),
            Expanded(child: _buildBody(c)),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(AppColors c) {
    if (_searching) {
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
      );
    }
    if (_lastQuery.isEmpty) {
      return _hint(
        icon: AppIcons.search,
        title: 'Search messages',
        subtitle:
            'Find prices, addresses or anything said in this conversation.',
        tertiary: c.contentTertiary,
      );
    }
    if (_results.isEmpty) {
      return _hint(
        icon: AppIcons.searchNoResults,
        title: 'No messages found',
        subtitle: 'Nothing in this conversation matches "$_lastQuery".',
        tertiary: c.contentTertiary,
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: _results.length,
      separatorBuilder: (_, __) => const SizedBox(height: AppSpace.xs),
      itemBuilder: (context, index) {
        final m = _results[index];
        return _SearchResultRow(
          message: m,
          partnerName: widget.partnerName,
          query: _lastQuery,
          onTap: () {
            final onTap = widget.onResultTap;
            Navigator.of(context).pop();
            if (onTap != null) onTap(m);
          },
        );
      },
    );
  }

  Widget _hint({
    required IconData icon,
    required String title,
    required String subtitle,
    required Color tertiary,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 44),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 42, color: tertiary),
            const SizedBox(height: 12),
            Text(
              title,
              style: TextStyle(
                  fontSize: 15, fontWeight: FontWeight.w600, color: tertiary),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, height: 1.5, color: tertiary),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchResultRow extends StatelessWidget {
  final Message message;
  final String partnerName;
  final String query;
  final VoidCallback onTap;

  const _SearchResultRow({
    required this.message,
    required this.partnerName,
    required this.query,
    required this.onTap,
  });

  /// Bolds every case-insensitive occurrence of [query] in [text].
  TextSpan _highlight(String text, Color base, Color mark) {
    final lower = text.toLowerCase();
    final q = query.toLowerCase();
    final spans = <TextSpan>[];
    var start = 0;
    while (true) {
      final idx = lower.indexOf(q, start);
      if (idx < 0) {
        spans.add(TextSpan(text: text.substring(start)));
        break;
      }
      if (idx > start) spans.add(TextSpan(text: text.substring(start, idx)));
      spans.add(TextSpan(
        text: text.substring(idx, idx + q.length),
        style: TextStyle(fontWeight: FontWeight.w700, color: mark),
      ));
      start = idx + q.length;
    }
    return TextSpan(
        style: TextStyle(fontSize: 13.5, height: 1.4, color: base),
        children: spans);
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    message.isMe ? 'You' : partnerName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: message.isMe ? c.accentText : c.contentSecondary,
                    ),
                  ),
                ),
                Text(
                  formatMessageStamp(context, message.timestamp),
                  style: TextStyle(fontSize: 11, color: c.contentTertiary),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text.rich(
              _highlight(message.text, c.contentPrimary, c.accentText),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }
}

// The report flow lives in widgets/report_sheet.dart (ReportSheet): one sheet
// for accounts, listings, applications and messages.

// ── Message info ─────────────────────────────────────────────────────────────

/// The full record of one message: the date and time it was sent and, for
/// your own, when it was delivered and read. Bubbles show only the clock; a
/// dispute needs the rest, so long-press → Info always has it.
Future<void> showMessageInfo(BuildContext context, Message message) {
  final c = AppColors.of(context);
  final use24 = MediaQuery.of(context).alwaysUse24HourFormat;
  final state = message.isMe ? chatSendStateOf(message) : null;
  String stamp(DateTime t) => chatInfoStamp(t, use24Hour: use24);
  final rows = <(String, String)>[
    (message.isMe ? 'Sent' : 'Received', stamp(message.timestamp)),
    if (state == ChatSendState.queued) ('Status', 'Waiting to send'),
    if (state == ChatSendState.failed) ('Status', 'Not sent'),
    if (message.deliveredAt != null) ('Delivered', stamp(message.deliveredAt!)),
    if (message.isMe && state == ChatSendState.sent) ('Delivered', 'Not yet'),
    if (message.seenAt != null) ('Read', stamp(message.seenAt!)),
    if (message.isMe && message.seenAt == null && state == ChatSendState.read)
      ('Read', 'Yes'),
  ];
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: c.surface,
    shape: const RoundedRectangleBorder(borderRadius: AppRadius.sheetTop),
    builder: (sheet) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Center(child: SheetHandle()),
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 12),
              child: Text('Message info',
                  style: Theme.of(sheet).textTheme.titleLarge),
            ),
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label,
                        style: TextStyle(
                            fontSize: 12.5, color: c.contentSecondary)),
                    const SizedBox(height: 2),
                    SelectableText(value,
                        style:
                            TextStyle(fontSize: 15, color: c.contentPrimary)),
                  ],
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

// ── Message long-press context menu ──────────────────────────────────────────

/// The menu for one message, opening out of the message itself.
///
/// The bubble does not move and is not redrawn ([LiftedMessage]). Everything
/// around it dims, evenly, and the actions grow from the bubble's near edge:
/// under it, or above it when there is no room below. Actions are callbacks;
/// null hides the row.
///
/// The dim is plain, not blurred. A blur behind a fading layer is only drawn
/// once the fade ends, so it used to snap on in a single frame.
Future<void> showMessageContextMenu(
  BuildContext context, {
  required Message message,
  required BuildContext bubble,
  VoidCallback? onReply,
  VoidCallback? onCopy,
  VoidCallback? onInfo,
  VoidCallback? onDeleteForMe,
  VoidCallback? onDeleteForEveryone,
  VoidCallback? onReport,
}) {
  HapticFeedback.mediumImpact();
  final navigator = Navigator.of(context, rootNavigator: true);
  final lifted = LiftedMessage.capture(
    bubble,
    overlay: navigator.overlay!.context.findRenderObject()! as RenderBox,
  );
  return navigator.push(
    _MessageMenuRoute(
      lifted: lifted,
      pageBuilder: (_, animation, __) => _MessageMenu(
        animation: animation,
        lifted: lifted,
        mine: message.isMe,
        onReply: onReply,
        onCopy: onCopy,
        onInfo: onInfo,
        onDeleteForMe: onDeleteForMe,
        onDeleteForEveryone: onDeleteForEveryone,
        onReport: onReport,
      ),
    ),
  );
}

class _MessageMenuRoute extends RawDialogRoute<void> {
  _MessageMenuRoute({required this.lifted, required super.pageBuilder})
      : super(
          barrierDismissible: true,
          barrierLabel: 'Message actions',
          // The menu paints its own dim, under the lifted bubble.
          barrierColor: Colors.transparent,
          transitionDuration: AppMotion.transition,
          // The menu animates its own parts, so the bubble can stay solid.
          transitionBuilder: (_, __, ___, child) => child,
          // Leaves an open keyboard where it is. Closing it would slide the
          // whole thread, and the message, out from under the menu.
          requestFocus: false,
        );

  final LiftedMessage? lifted;

  @override
  Duration get reverseTransitionDuration => AppMotion.state;

  @override
  void dispose() {
    lifted?.dispose();
    super.dispose();
  }
}

class _MessageMenu extends StatefulWidget {
  final Animation<double> animation;
  final LiftedMessage? lifted;
  final bool mine;
  final VoidCallback? onReply;
  final VoidCallback? onCopy;
  final VoidCallback? onInfo;
  final VoidCallback? onDeleteForMe;
  final VoidCallback? onDeleteForEveryone;
  final VoidCallback? onReport;

  const _MessageMenu({
    required this.animation,
    required this.lifted,
    required this.mine,
    this.onReply,
    this.onCopy,
    this.onInfo,
    this.onDeleteForMe,
    this.onDeleteForEveryone,
    this.onReport,
  });

  static const double _cardPadding = 6;
  static const double _cardBorder = 0.5;

  @override
  State<_MessageMenu> createState() => _MessageMenuState();
}

class _MessageMenuState extends State<_MessageMenu> {
  static const double _width = 236;
  static const double _gap = AppSpace.sm;
  static const double _edge = 12;

  late final CurvedAnimation _dim = CurvedAnimation(
    parent: widget.animation,
    curve: AppMotion.enter,
    reverseCurve: AppMotion.exit,
  );
  late final CurvedAnimation _fade = CurvedAnimation(
    parent: widget.animation,
    curve: const Interval(0, 0.6, curve: Curves.easeOut),
    reverseCurve: AppMotion.exit,
  );
  late final CurvedAnimation _grow = CurvedAnimation(
    parent: widget.animation,
    curve: Curves.easeOutCubic,
    reverseCurve: AppMotion.exit,
  );
  late final Animation<double> _scale =
      Tween<double>(begin: 0.6, end: 1).animate(_grow);

  @override
  void dispose() {
    _dim.dispose();
    _fade.dispose();
    _grow.dispose();
    super.dispose();
  }

  /// One action. Taller when the phone's text is larger, and the same number
  /// the menu is placed with, so it always fits where it was put.
  static double _rowHeight(BuildContext context) =>
      math.max(46, MediaQuery.textScalerOf(context).scale(14.5) * 1.4 + 18);

  bool get _hasPrimary =>
      widget.onReply != null || widget.onCopy != null || widget.onInfo != null;

  bool get _hasDestructive =>
      widget.onDeleteForMe != null ||
      widget.onDeleteForEveryone != null ||
      widget.onReport != null;

  int get _actionCount => [
        widget.onReply,
        widget.onCopy,
        widget.onInfo,
        widget.onDeleteForMe,
        widget.onDeleteForEveryone,
        widget.onReport,
      ].where((a) => a != null).length;

  @override
  Widget build(BuildContext context) {
    // A dialog route brings no Material, so text here would fall back to the
    // framework's error style (yellow underlines).
    return Material(
      type: MaterialType.transparency,
      child: LayoutBuilder(builder: (context, box) {
        final padding = MediaQuery.paddingOf(context);
        final keyboard = MediaQuery.viewInsetsOf(context).bottom;
        final height = _actionCount * _rowHeight(context) +
            2 * (_MessageMenu._cardPadding + _MessageMenu._cardBorder) +
            (_hasPrimary && _hasDestructive ? AppSpace.sm : 0);

        final ceiling = padding.top + _edge;
        final floor =
            box.maxHeight - math.max(keyboard, padding.bottom) - _edge;
        final bubble = widget.lifted?.bounds ??
            Rect.fromCenter(
                center: box.biggest.center(Offset.zero), width: _width, height: 0);

        final below = bubble.bottom + _gap + height <= floor;
        final above = !below && bubble.top - _gap - height >= ceiling;
        final top = below
            ? bubble.bottom + _gap
            : above
                ? bubble.top - _gap - height
                // A message taller than the screen: over its lower end.
                : math.max(ceiling, floor - height);
        final left = (widget.mine ? bubble.right - _width : bubble.left)
            .clamp(_edge, math.max(_edge, box.maxWidth - _width - _edge))
            .toDouble();

        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                onTap: () => Navigator.of(context).pop(),
                child: FadeTransition(
                  opacity: _dim,
                  child: ColoredBox(
                    color: ChatColors.of(context)
                        .mediaScrim
                        .withValues(alpha: 0.35),
                  ),
                ),
              ),
            ),
            if (widget.lifted?.build() case final Widget message)
              message,
            Positioned(
              top: top,
              left: left,
              child: FadeTransition(
                opacity: _fade,
                child: ScaleTransition(
                  scale: _scale,
                  alignment: Alignment(widget.mine ? 0.85 : -0.85, above ? 1 : -1),
                  child: _actions(context),
                ),
              ),
            ),
          ],
        );
      }),
    );
  }

  Widget _actions(BuildContext context) {
    final c = AppColors.of(context);
    return _ActionsCard(
      width: _width,
      children: [
        if (widget.onReply case final onReply?)
          _actionRow(context, AppIcons.reply, 'Reply', onReply),
        if (widget.onCopy case final onCopy?)
          _actionRow(context, AppIcons.copy, 'Copy', onCopy),
        if (widget.onInfo case final onInfo?)
          _actionRow(context, AppIcons.messageInfo, 'Info', onInfo),
        if (_hasPrimary && _hasDestructive)
          const SizedBox(height: AppSpace.sm),
        if (widget.onDeleteForMe case final onDelete?)
          _actionRow(context, AppIcons.delete, 'Delete for me', onDelete,
              color: c.criticalText),
        if (widget.onDeleteForEveryone case final onDelete?)
          _actionRow(context, AppIcons.delete, 'Delete for everyone', onDelete,
              color: c.criticalText),
        if (widget.onReport case final onReport?)
          _actionRow(context, AppIcons.report, 'Report', onReport,
              color: c.cautionText),
      ],
    );
  }

  Widget _actionRow(
    BuildContext context,
    IconData icon,
    String label,
    VoidCallback onTap, {
    Color? color,
  }) {
    final c = AppColors.of(context);
    return InkWell(
      onTap: () {
        HapticFeedback.selectionClick();
        Navigator.of(context).pop();
        onTap();
      },
      child: SizedBox(
        height: _rowHeight(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color: color ?? c.contentPrimary),
                ),
              ),
              Icon(icon, size: 20, color: color ?? c.contentSecondary),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActionsCard extends StatelessWidget {
  final double width;
  final List<Widget> children;

  const _ActionsCard({required this.width, required this.children});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.lgAll,
        border: Border.all(
            color: c.borderHairline, width: _MessageMenu._cardBorder),
        boxShadow: AppElevation.floating(Theme.of(context).brightness),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: AppRadius.lgAll,
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: _MessageMenu._cardPadding),
          child: Column(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ),
    );
  }
}
