import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/post_model.dart';
import '../providers/connectivity_provider.dart';
import '../services/post_service.dart';
import '../theme/app_icons.dart';
import '../theme/tokens.dart';
import '../utils/avatar_images.dart';
import '../utils/error_mapper.dart';
import '../widgets/loading_empty_offline.dart';
import 'post_detail_screen.dart';

/// A JOB OPENED FROM JUST ITS ID OPENS ON THE TAP.
///
/// Notifications, chat links and deep links know a post's id, not the post.
/// They used to fetch it and THEN push the page, so on a slow network a tap
/// did nothing visible; the person tapped again, and every tap's fetch pushed
/// its own copy when the network came back (owner report from the S20+,
/// 2026-12-14: six "Laptop Repairs" pages to back out of). This screen is
/// pushed at once: the list underneath is covered, so it cannot be tapped
/// again, and the job loads here, with one quiet loader, then becomes the
/// ordinary job page. Gone, failed and offline each say so in place.
class PostByIdScreen extends StatefulWidget {
  const PostByIdScreen({
    super.key,
    required this.postId,
    this.goneTitle = 'This request is no longer available',
  });

  final String postId;

  /// What a deleted or hidden post says.
  final String goneTitle;

  @override
  State<PostByIdScreen> createState() => _PostByIdScreenState();
}

class _PostByIdScreenState extends State<PostByIdScreen> {
  late Future<PostModel?> _load = _fetch();

  Future<PostModel?> _fetch() async {
    final post = await PostService.getPostById(widget.postId);
    // The author's face is decoded before the page is drawn (the feed would
    // have warmed it; a notification never did).
    if (post != null) await warmSmallAvatar(post.authorAvatar);
    return post;
  }

  void _retry() => setState(() => _load = _fetch());

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<PostModel?>(
      future: _load,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          // Offline, the request waits and finishes by itself when the
          // network is back (checked on the S20+); meanwhile one quiet line
          // says why, the same words as the chat header.
          final offline = context.select<ConnectivityProvider, bool>((p) => p.isOffline);
          return Scaffold(
            appBar: AppBar(),
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
                  if (offline) ...[
                    const SizedBox(height: 16),
                    Text(
                      'Waiting for network',
                      style: TextStyle(color: AppColors.of(context).contentSecondary, fontSize: 13.5),
                    ),
                  ],
                ],
              ),
            ),
          );
        }
        final post = snap.data;
        if (post != null) return PostDetailScreen(post: post);
        final Widget body;
        if (snap.hasError) {
          body = ErrorMapper.isConnectivityError(snap.error)
              ? OfflineEmptyView(onRetry: _retry)
              : ErrorRetryView(
                  message: ErrorMapper.toMessage(snap.error, context: ErrorContext.loadContent),
                  onRetry: _retry,
                );
        } else {
          body = EmptyStateView(
            icon: AppIcons.myPosts,
            title: widget.goneTitle,
            subtitle: 'It may have been deleted or closed by the person who posted it.',
          );
        }
        return Scaffold(appBar: AppBar(), body: body);
      },
    );
  }
}
