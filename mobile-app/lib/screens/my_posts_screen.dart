import 'package:flutter/material.dart';
import '../theme/app_icons.dart';

import 'package:provider/provider.dart';

import '../models/post_model.dart';
import '../providers/app_provider.dart';
import '../services/hire_again_cache.dart';
import '../services/jobs_service.dart';
import '../services/mpesa_service.dart';
import '../services/user_profile_service.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../widgets/loading_empty_offline.dart';
import '../widgets/post_card.dart';
import '../widgets/post_flows.dart';

/// The profile's activity-management surface: every post the user has
/// authored (requests, offers and job posts), newest first, rendered with the
/// standard feed card.
///
/// Tapping a post opens [openListingManagement] — the same canonical detail
/// screen Discover and the Jobs tab open. This screen used to jump straight to
/// the Job Lifecycle Detail, which meant the owner of one job saw applicants
/// from one entry point and a payment timeline from another. The lifecycle view
/// is now one tap further in, on the listing itself, where both roles can reach
/// it.
///
/// SEARCH IS A FILTER OVER WHAT IS ALREADY HERE, NOT A QUERY.
/// [UserProfileService.getAuthoredPosts] returns the author's whole history in
/// one call and there is no pagination, so every post the search can match is
/// already in memory. Typing therefore costs nothing: no request, no loading
/// state, no way for the list to disagree with itself mid-keystroke. It matches
/// TITLE and PROFESSION because those are the two things an author actually
/// remembers a post by — description is long free text that makes a short query
/// match almost everything, and location is already how the cards read.
class MyPostsScreen extends StatefulWidget {
  final String userId;

  /// Render the BODY only, with no Scaffold and no AppBar.
  ///
  /// The Activity tab hosts this screen inside its own chrome. Without this
  /// the tab would stack a second app bar under its own header — the classic
  /// symptom of a screen being reused as a tab without anyone deciding who
  /// owns the title.
  final bool embedded;

  const MyPostsScreen({
    super.key,
    required this.userId,
    this.embedded = false,
  });

  @override
  State<MyPostsScreen> createState() => _MyPostsScreenState();
}

class _MyPostsScreenState extends State<MyPostsScreen> {
  late Future<List<PostModel>> _future;
  final _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _future = _loadPosts();
  }

  /// The posts, and in the background whether each finished job's provider
  /// can be hired again, so that job opens with its final bottom bar
  /// (services/hire_again_cache.dart). This screen is built at startup.
  Future<List<PostModel>> _loadPosts() {
    final future = UserProfileService.getAuthoredPosts(widget.userId);
    future.then(
      (posts) {
        HireAgainCache.instance.warmFromPosts(widget.userId, posts);
        // And each job's completion status, for its status card and bar.
        JobsService.warmJobStatuses(posts);
        // And whether each assigned job is paid, for its pay button.
        MpesaService.warmSecured(posts);
      },
      onError: (Object _) {},
    );
    return future;
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final next = _loadPosts();
    setState(() => _future = next);
    await next.catchError((_) => const <PostModel>[]);
  }

  void _clearSearch() {
    _search.clear();
    setState(() => _query = '');
  }

  @override
  Widget build(BuildContext context) {
    final body = _body(context);
    if (widget.embedded) return body;
    return Scaffold(
      appBar: AppBar(title: const Text('My Posts')),
      body: body,
    );
  }

  Widget _body(BuildContext context) {
    // Rebuild only when a post is created, edited or archived. All three are
    // replaced, not mutated.
    final archived = context.select<AppProvider, Set<String>>((p) => p.archivedPostIds);
    final created = context.select<AppProvider, List<PostModel>>((p) => p.createdPosts);
    final edited = context.select<AppProvider, Map<String, PostModel>>((p) => p.editedPosts);
    return FutureBuilder<List<PostModel>>(
        future: _future,
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const FeedSkeletonList();
          }
          if (snap.hasError) {
            return Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(AppIcons.unreachable,
                      size: 40,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? AppTheme.darkTextTertiary
                          : AppTheme.lightTextTertiary),
                  const SizedBox(height: 12),
                  const Text("Couldn't load your posts."),
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: _refresh,
                    icon: const Icon(AppIcons.refresh, size: 18),
                    label: const Text('Retry'),
                  ),
                ],
              ),
            );
          }
          // Edits replace rows in place, so they can come last: an archived
          // id is gone whichever copy of it was showing.
          final posts = withEdited(
            withoutArchived(
              withCreated(snap.data ?? const <PostModel>[], created, authorId: widget.userId),
              archived,
            ),
            edited,
          );
          // Nothing authored yet is a different situation from "nothing
          // matches", and it gets the empty state rather than a search box over
          // an empty list.
          if (posts.isEmpty) {
            return const EmptyStateView(
              icon: AppIcons.myPosts,
              title: 'No posts yet',
              subtitle:
                  'Your requests, offers and job posts will appear here so you can manage them.',
            );
          }
          final visible = searchAuthoredPosts(posts, _query);
          return Column(
            children: [
              _SearchField(
                controller: _search,
                hasQuery: _query.isNotEmpty,
                onChanged: (v) {
                  if (v == _query) return;
                  setState(() => _query = v);
                },
                onClear: _clearSearch,
              ),
              Expanded(
                // Pull-to-refresh stays available while filtered, so the list
                // is never a dead end — hence a scrollable no-match state
                // rather than a centred Column.
                child: RefreshIndicator(
                  onRefresh: _refresh,
                  child: visible.isEmpty
                      ? ListView(
                          padding: const EdgeInsets.fromLTRB(32, 64, 32, 24),
                          children: [
                            _NoMatches(query: _query, onClear: _clearSearch),
                          ],
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(AppSpace.gutter, AppSpace.xs, AppSpace.gutter, AppSpace.fabClearance),
                          itemCount: visible.length,
                          itemBuilder: (context, i) {
                            final post = visible[i];
                            return PostCard(
                              post: post,
                              onTap: () => openListingManagement(context, post),
                            );
                          },
                        ),
                ),
              ),
            ],
          );
        },
    );
  }
}

class _SearchField extends StatelessWidget {
  final TextEditingController controller;
  final bool hasQuery;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  const _SearchField({
    required this.controller,
    required this.hasQuery,
    required this.onChanged,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      child: TextField(
        controller: controller,
        textInputAction: TextInputAction.search,
        onChanged: onChanged,
        decoration: InputDecoration(
          hintText: 'Search by title or profession',
          isDense: true,
          prefixIcon: Icon(
            AppIcons.search,
            size: 18,
            color:
                isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary,
          ),
          suffixIcon: hasQuery
              ? IconButton(
                  icon: const Icon(AppIcons.close, size: 18),
                  tooltip: 'Clear search',
                  onPressed: onClear,
                )
              : null,
        ),
      ),
    );
  }
}

class _NoMatches extends StatelessWidget {
  final String query;
  final VoidCallback onClear;

  const _NoMatches({required this.query, required this.onClear});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final tertiary =
        isDark ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;
    return Column(
      children: [
        Icon(AppIcons.search, size: 34, color: tertiary),
        const SizedBox(height: 14),
        Text(
          'No posts match "$query"',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 6),
        Text(
          'Search looks at the title and the profession.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 14),
        TextButton.icon(
          onPressed: onClear,
          icon: const Icon(AppIcons.close, size: 18),
          label: const Text('Clear search'),
        ),
      ],
    );
  }
}

/// [posts] without the ones archived this session ([AppProvider.archivedPostIds]).
/// Applied after [withCreated], so a post created and then deleted in the same
/// session is gone too.
///
/// This screen loads the author's history ONCE into its own future, so a post
/// deleted from its detail screen used to stay listed until a pull-to-refresh
/// fetched the list again. Filtering against what AppProvider knows was deleted
/// removes it the moment the delete succeeds, from any entry point, with no
/// reload and no skeleton flash. Returns [posts] itself when nothing applies.
List<PostModel> withoutArchived(List<PostModel> posts, Set<String> archived) {
  if (archived.isEmpty) return posts;
  return posts.where((p) => !archived.contains(p.id)).toList();
}

/// [posts] with the ones [authorId] created this session
/// ([AppProvider.createdPosts]) that it does not have yet, on top.
///
/// The counterpart of [withoutArchived]: a post published after this screen
/// loaded its list used to be missing until a pull-to-refresh. Once a load does
/// include it, the loaded row wins — it is the server's current copy, and the
/// id is only listed once. Posts by anyone else are ignored, so this screen can
/// never show another account's listing. Returns [posts] itself when nothing
/// is missing.
List<PostModel> withCreated(
  List<PostModel> posts,
  List<PostModel> created, {
  required String authorId,
}) {
  if (created.isEmpty) return posts;
  final have = {for (final p in posts) p.id};
  final missing = created
      .where((p) => p.authorUserId == authorId && !have.contains(p.id))
      .toList();
  if (missing.isEmpty) return posts;
  return [...missing, ...posts];
}

/// [posts] with each one the author edited this session
/// ([AppProvider.editedPosts]) replaced by the server's copy from that edit.
///
/// The third of the three merges: a listing switched from a request to an
/// offer on its detail screen used to keep its old kind here until a
/// pull-to-refresh, because this screen holds its own once-loaded copy.
/// Same position, newer row. Returns [posts] itself when nothing applies.
List<PostModel> withEdited(List<PostModel> posts, Map<String, PostModel> edited) {
  if (edited.isEmpty || !posts.any((p) => edited.containsKey(p.id))) return posts;
  return [for (final p in posts) edited[p.id] ?? p];
}

/// Filter an author's own posts by [query], matching TITLE or PROFESSION.
///
/// Case-insensitive, and whitespace is collapsed so a stray double space still
/// finds the post. An empty query is the identity: it returns the same list,
/// which is what makes clearing the box restore everything for free.
///
/// Deliberately does NOT search description or location. A short query against
/// long free text matches almost every post, which is worse than no search at
/// all; location is already how the cards read.
List<PostModel> searchAuthoredPosts(List<PostModel> posts, String query) {
  final q = query.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim();
  if (q.isEmpty) return posts;
  return posts
      .where((p) =>
          p.title.toLowerCase().contains(q) ||
          p.category.name.toLowerCase().contains(q))
      .toList();
}
