import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/filter_selection.dart';
import '../models/post_model.dart';
import '../models/theme_preference.dart';
import '../services/post_service.dart';
import '../services/category_schema_service.dart';
import '../services/chat_store.dart';
import '../services/chat_sync.dart';
import '../services/filter_history_service.dart';
import '../services/application_service.dart';
import '../services/auth_service.dart';
import '../services/cache_service.dart';
import '../services/feed_pager.dart';
import '../services/feed_service.dart';
import '../services/feed_snapshot.dart';
import '../services/interaction_tracker.dart';
import '../services/jobs_service.dart';
import '../services/launch_sequence.dart';
import '../services/outbox_store.dart';
import '../services/session_scope.dart';
import '../services/startup_prefetch.dart';
import '../utils/error_mapper.dart';
import '../utils/feature_errors.dart';
import '../utils/feed_scope.dart';
import '../utils/proximity.dart';
import '../utils/feed_images.dart';
import '../utils/post_photos.dart';
import '../utils/avatar_images.dart';
import 'connectivity_provider.dart' show NetworkHealth;

class AppProvider extends ChangeNotifier implements SessionScoped {
  ThemePreference _themePreference = ThemePreference.system;
  List<PostModel> _posts = [];
  List<PostModel> _urgentPosts = [];
  List<Conversation> _conversations = [];
  
  // Loading states
  bool _isLoadingPosts = false;
  bool _isLoadingUrgentPosts = false;
  bool _isLoadingConversations = false;
  bool _isPosting = false;

  /// One error slot per feature — see utils/feature_errors.dart.
  ///
  /// This replaces a single shared `String? _error` that five features wrote and
  /// four read, which both leaked one feature's failure into another's UI and
  /// erased failures before they could be shown (loadPosts and loadUrgentPosts run
  /// concurrently and each cleared the slot on entry).
  final FeatureErrors _errors = FeatureErrors();
  
  // Filter state.
  //
  // `difficulty` is deliberately absent. It was written by the client on every
  // post (always 'medium', because the posting flow stopped asking years of
  // rows ago), read by no ranking signal, and offered as a filter whose Easy
  // and Hard options matched zero rows in the entire production corpus — so
  // choosing either emptied Discover completely. The column and the server
  // parameter are untouched; the client simply no longer asks the question.
  String _searchQuery = '';
  String _selectedFilter = 'All';
  Set<String> _selectedCategories = {};
  String _selectedCity = '';
  String _selectedArea = '';
  RangeValues _priceRange = const RangeValues(
    FilterSelection.priceFloor,
    FilterSelection.priceCeiling,
  );
  Urgency? _selectedUrgency;

  // ── Viewer context (drives the recommendation engine) ────────────────────
  //
  // Replaces `_priorityLocationCity`, which was set on every sign-in and read
  // by nothing: no sort, no filter, no query parameter. Proximity is now real
  // coordinates travelling to the ranking engine, never a city substring —
  // see _docs/RECOMMENDATION_ENGINE_AUDIT.md §3.2.
  String? _viewerUserId;
  double? _viewerLatitude;
  double? _viewerLongitude;

  /// Bumped whenever the signed-in user's profile or profession changes, so a
  /// ranking computed under the old profile can be recognised as stale without
  /// this provider having to know what a profession is.
  int _profileRevision = 0;

  // ── Feed stability ────────────────────────────────────────────────────────
  //
  // Discover renders a FROZEN ranking. See services/feed_snapshot.dart for the
  // full argument; the short version is that ranking used to be something the
  // feed did while you were reading it, and four independent callers were each
  // allowed to re-sort the cards under the reader's thumb.
  //
  // `_installed` is the ranking on screen. `_pending` is a newer one that has
  // been computed but NOT shown, because showing it would move things the user
  // is looking at. `_posts` stays the mutable working list so that local
  // splices (an optimistic insert, an archive) keep working — they change the
  // contents, never the order.

  /// The ranking currently on screen. Null until the first one lands.
  FeedSnapshot? _installed;

  /// A newer ranking, computed and waiting for permission to land.
  FeedSnapshot? _pending;

  /// Bumped every time a snapshot is installed. Discover keys its list on this
  /// so a REPLACEMENT crossfades, while an in-place edit of the same ranking (an
  /// optimistic insert, an archive, an "Applied" badge flipping) rebuilds the
  /// existing list and keeps its scroll position.
  int _feedGeneration = 0;

  /// Bumped on EVERY install, visible or not — unlike [_feedGeneration], which
  /// only moves when the head of the feed changes. A next page fetched for one
  /// ranking must never be appended to another, and an install that changes
  /// nothing above the fold still starts a new feed with its own cursor.
  int _installSeq = 0;

  /// A next page is being fetched. One at a time: Discover asks on every frame
  /// the reader spends near the end of the list.
  bool _isLoadingMorePosts = false;

  /// The last next-page fetch failed. Shown as a retry at the foot of the feed,
  /// never as [discoverError] — the posts above it are perfectly good.
  bool _loadMorePostsFailed = false;


  /// Whether Discover is the visible tab. A rebuild that arrives while the user
  /// is somewhere else can simply be installed — there is nothing on screen to
  /// disturb, which is the quietest possible way to refresh.
  bool _discoverVisible = true;

  /// Whether the identity the feed is ranked for is KNOWN.
  ///
  /// The first ranking waits for it. Without this the cold start ranks
  /// anonymously, paints, and then re-ranks the instant the restored session
  /// resolves — a full reorder about a second after Discover appears, every
  /// single launch.
  ///
  /// Normally set by the launch ranking (StartupPrefetch resolves the restored
  /// uid before the first frame); [setViewer] and [_viewerGrace] are the two
  /// fallbacks for when that could not run.
  bool _viewerResolved = false;
  Timer? _viewerGraceTimer;

  /// How long the first ranking waits for an identity before going ahead
  /// without one. Long enough for a restored Firebase session to resolve, short
  /// enough that a signed-out browser is not kept waiting.
  ///
  /// A BACKSTOP now rather than the normal path: the launch ranking already
  /// waited for Firebase off-screen, so this only fires when the prefetch never
  /// ran (widget tests) or died.
  static const Duration _viewerGrace = Duration(milliseconds: 900);

  /// Whether the reader is somewhere other than the top of the feed.
  ///
  /// Scrolling is the clearest statement of "I am reading this" the app ever
  /// receives, and the two remaining paths that may replace a visible feed
  /// without being asked — swapping out the on-disk placeholder, and gaining
  /// coordinates for the first time — are exactly the ones that land a second or
  /// two into a launch, which is precisely when someone has started to scroll.
  /// While this is true they are offered instead. See [_shouldInstall].
  bool _readerEngaged = false;

  /// Rankings for questions the user has recently asked, keyed by
  /// [FeedIdentity.queryKey] — All, Requests, Offers, and whatever filtered
  /// pages they passed through.
  ///
  /// Switching tabs used to mean skeletons: the installed page answered another
  /// question, so Discover had nothing to render until a scoped fetch came back.
  /// The ranking for that tab was usually a few seconds old and perfectly good —
  /// it had simply been thrown away. Keeping it makes a tab switch instant, and
  /// [_warmOtherScopes] makes the FIRST switch instant too by computing the
  /// other two tabs at launch, while nobody is looking at them.
  final Map<String, FeedSnapshot> _snapshotsByQuery = {};

  /// Enough for the three tabs plus a couple of filtered pages. Bounded because
  /// this is a convenience cache, not a store of record.
  static const int _rememberedQueries = 6;


  /// Monotonic request ids. Typing "electrician" used to fire eleven full feed
  /// queries with nothing sequencing them, so a slow early response could land
  /// after a fast later one and overwrite it (audit §3.7).
  int _postsRequestSeq = 0;
  Timer? _searchDebounce;

  /// Long enough to swallow a burst of typing, short enough that the feed
  /// still feels like it is responding to the keyboard.
  static const Duration _searchDebounceDelay = Duration(milliseconds: 350);

  /// Post ids the current user has applied to / sent an offer on. Server-derived
  /// (from the applications table) so the "Applied / Offer sent" state is TRUE
  /// across refreshes, tab switches and app restarts — not a per-session flag
  /// that reverts on the next feed load and re-invites a duplicate.
  Set<String> _appliedPostIds = {};

  /// The account [_appliedPostIds] belongs to, and the account it is KNOWN
  /// for (read from disk or the server, not merely started). See
  /// [appliedStateKnown].
  String _appliedUid = '';
  String _appliedKnownFor = '';

  /// Bumped by every load and by sign-out, so an answer that arrives for a
  /// superseded load is dropped instead of installed.
  int _appliedLoadGen = 0;

  /// Applies recorded while a load is in flight, merged into its answer.
  final Set<String> _appliedDuringLoad = {};

  /// Posts the current user archived (deleted) this session.
  ///
  /// Screens that hold their OWN copy of a post list — My Posts loads the
  /// author's history once into its own future — filter these out, so a
  /// delete made anywhere (the post's detail screen, Discover) leaves every
  /// list at once instead of lingering until a pull-to-refresh. Replaced, never
  /// mutated, so `context.select` sees each change.
  Set<String> _archivedPostIds = const {};

  /// See [_archivedPostIds].
  Set<String> get archivedPostIds => _archivedPostIds;

  /// Listings the current user created this session, newest first — the
  /// counterpart of [_archivedPostIds]. My Posts adds the ones its own
  /// once-loaded list does not have yet, so a new post is there the moment it
  /// is published instead of after a pull-to-refresh. Jobs are included as
  /// their [PostModel] (`JobModel.toPostModel`), the shape My Posts lists.
  /// Replaced, never mutated, so `context.select` sees each change.
  List<PostModel> _createdPosts = const [];

  /// See [_createdPosts].
  List<PostModel> get createdPosts => _createdPosts;

  void _recordCreated(PostModel post) {
    _createdPosts = [post, ..._createdPosts.where((p) => p.id != post.id)];
  }

  /// Listings the current user EDITED this session (so far: switched between a
  /// request and an offer), by id, as the server returned them. The third
  /// counterpart of [_archivedPostIds] and [_createdPosts]: My Posts shows
  /// these in place of its once-loaded copy, so the change is there when the
  /// author goes back instead of after a pull-to-refresh.
  /// Replaced, never mutated, so `context.select` sees each change.
  Map<String, PostModel> _editedPosts = const {};

  /// See [_editedPosts].
  Map<String, PostModel> get editedPosts => _editedPosts;

  /// Put the server's copy of an edited listing everywhere this provider
  /// holds it. An EDIT, not an install: the row keeps its place in the feed on
  /// screen and nothing crossfades (see [_splice]).
  void applyPostEdit(PostModel updated) {
    _editedPosts = {..._editedPosts, updated.id: updated};
    if (_createdPosts.any((p) => p.id == updated.id)) {
      _createdPosts = [
        for (final p in _createdPosts) p.id == updated.id ? updated : p,
      ];
    }
    if (_posts.any((p) => p.id == updated.id)) {
      _splice((posts) {
        final i = posts.indexWhere((p) => p.id == updated.id);
        if (i >= 0) posts[i] = updated;
      });
      _cachePostsIfDefault();
    }
    notifyListeners();
  }

  // Getters
  /// The user's theme choice (Device Default / Light / Dark).
  ThemePreference get themePreference => _themePreference;

  /// Fed straight to `MaterialApp.themeMode`.
  ThemeMode get themeMode => _themePreference.themeMode;
  /// Whether the current user has already applied / sent an offer on [postId].
  bool hasAppliedTo(String postId) => _appliedPostIds.contains(postId);

  /// How many listings the current user has responded to.
  ///
  /// Exists so the Activity tab's "Applied" list can be re-keyed the moment
  /// [markApplied] fires: the tabs live in an IndexedStack and therefore keep
  /// their state, so a provider who applied and then walked straight to
  /// Activity would otherwise be shown a list fetched before they applied.
  int get appliedCount => _appliedPostIds.length;
  List<PostModel> get posts => _posts;
  List<PostModel> get urgentPosts => _urgentPosts;
  List<Conversation> get conversations => _conversations;
  bool get isLoadingPosts => _isLoadingPosts;

  /// Whether the feed on screen continues past its last card. False for a
  /// placeholder (disk, re-scoped tab) — the real page that replaces it brings
  /// its own cursor.
  bool get feedHasMore => _installed?.hasMore ?? false;
  bool get isLoadingMorePosts => _isLoadingMorePosts;
  bool get loadMorePostsFailed => _loadMorePostsFailed;

  /// The reader has reached the genuine end of the marketplace for this
  /// question — a live feed whose cursor is spent, not a placeholder.
  bool get feedExhausted {
    final installed = _installed;
    return installed != null && !installed.fromCache && !installed.hasMore;
  }
  bool get isLoadingUrgentPosts => _isLoadingUrgentPosts;
  bool get isLoadingConversations => _isLoadingConversations;
  bool get isPosting => _isPosting;
  /// Why the Discover feed failed to load, or null. Read ONLY by Discover.
  ///
  /// The generic `error` getter this replaces was read by Discover, Jobs and
  /// the posting screen alike, so each of them could render another's failure.
  String? get discoverError => _errors[AppFeature.discover];


  /// Why the last create/archive failed, or null.
  String? get postingError => _errors[AppFeature.posting];

  /// Why urgent requests failed to load, or null.
  String? get urgentError => _errors[AppFeature.urgent];

  /// Why the conversation list failed to load, or null.
  String? get messagesError => _errors[AppFeature.messages];

  String get searchQuery => _searchQuery;
  String get selectedFilter => _selectedFilter;
  Set<String> get selectedCategories => _selectedCategories;
  String get selectedCity => _selectedCity;
  String get selectedArea => _selectedArea;
  RangeValues get priceRange => _priceRange;
  Urgency? get selectedUrgency => _selectedUrgency;

  /// The whole filter set as one value — what the sheet edits and what history
  /// stores. Reading it is how a caller asks "what is in force right now?"
  /// without reaching for six separate getters that could drift apart.
  FilterSelection get filterSelection => FilterSelection(
        categories: Set<String>.from(_selectedCategories),
        city: _selectedCity,
        area: _selectedArea,
        minPrice: _priceRange.start,
        maxPrice: _priceRange.end,
        urgency: _selectedUrgency,
      );

  /// Category / profession names seen from the server this session.
  ///
  /// ACCUMULATED, never recomputed from what is on screen. Reading `_posts`
  /// directly looked equivalent and was not: the moment a filter is in force,
  /// `_posts` is the FILTERED page, so the vocabulary collapsed to the very
  /// categories the user had already chosen. Caught on the S20+ — with a
  /// Plumbing filter applied, typing "cleaning" resolved to "cleaning" because
  /// "Cleaning" was no longer anywhere in view.
  final Set<String> _seenCategoryNames = {};

  void _rememberCategoryNames(Iterable<String> names) {
    for (final name in names) {
      final trimmed = name.trim();
      if (trimmed.isNotEmpty) _seenCategoryNames.add(trimmed);
    }
  }

  /// Category / profession names this build can meaningfully filter by: the
  /// server-driven registry plus every name the feed has returned this session.
  ///
  /// The corpus half is the part that matters for custom professions. The
  /// registry has "House Cleaning"; production also holds posts filed under
  /// "Cleaning", "Cooking", "Nyama Choma" and four other names nobody can pick
  /// from a chip. Including them lets [Category.resolveFilterName] fold a typed
  /// "cleaning" onto the "Cleaning" the rows really use, and lets the sheet
  /// suggest it before the user guesses the capitalisation wrong.
  Set<String> get knownCategoryNames {
    final names = <String>{
      for (final c in CategorySchemaService.instance.categories) c.name,
      ..._seenCategoryNames,
      // Whatever is already selected stays offerable even if this session's
      // feed happens not to contain it.
      ..._selectedCategories,
    };
    names.removeWhere((n) => n.trim().isEmpty);
    return names;
  }

  /// Identity of the installed snapshot, bumped on every replacement. Discover
  /// keys its list on this to crossfade one ranking into the next.
  int get feedGeneration => _feedGeneration;

  /// The question the ranking on screen answers: its scope, filters and search.
  /// Two generations with the same question are two answers to it, which
  /// Discover swaps differently from two different questions (FeedSwitcher).
  String? get feedQuestion => _installed?.identity.queryKey;

  /// What Discover is entitled to render right now — see [FeedPresentation].
  ///
  /// The screen used to derive this from `isLoadingPosts` and `posts.isEmpty`,
  /// which cannot distinguish "no request has run yet" from "the request ran and
  /// found nothing". At cold start the first ranking waits for the viewer
  /// identity ([_viewerGrace]), so for that window nothing was loading and the
  /// list was empty — and Discover announced an empty marketplace to every user
  /// opening the app, before the skeletons it should have shown instead.
  ///
  /// Absence of an answer resolves to [FeedPresentation.loading], the default.
  /// [FeedPresentation.empty] requires evidence and is terminal.
  FeedPresentation get feedPresentation => FeedPresentation.resolve(
        hasVisiblePosts: filteredPosts.isNotEmpty,
        hasAnswerForCurrentQuery: _hasAnswerForCurrentQuery,
        isLoading: _isLoadingPosts,
        hasError: _errors[AppFeature.discover] != null,
      );

  /// Whether a COMPLETED load stands behind what is (or is not) on screen for
  /// the question being asked right now.
  ///
  /// Excludes the on-disk placeholder deliberately: it is old by definition, so
  /// it may keep the screen alive but may never be the evidence behind "no posts
  /// found". Excludes a snapshot built for another tab or another filter set for
  /// the obvious reason — the Offers page says nothing about Requests.
  ///
  /// And excludes EVERYTHING until the viewer is resolved. A page fetched before
  /// the app knows who is signed in was computed for a viewer that is about to
  /// stop existing; treating it as an answer is what let a pre-identity result
  /// put "No posts found" on screen and then send Discover back to skeletons the
  /// moment the real identity landed — the empty→shimmer→feed sequence, which
  /// the presentation rule alone could not prevent because the pre-identity page
  /// looked like a perfectly good answer to a question nobody had asked yet.
  bool get _hasAnswerForCurrentQuery {
    if (!_viewerResolved) return false;
    final installed = _installed;
    if (installed == null || installed.fromCache) return false;
    return installed.identity
        .answersSameQuestionAs(_identityFor(_scopeForFilter, _currentFilters));
  }


  /// True when the ranking on screen came from the recommendation engine rather
  /// than the chronological fallback.
  bool get isFeedRanked => _installed?.isRanked ?? false;

  /// True when the server had enough about this viewer to personalise.
  bool get isFeedPersonalised => _installed?.personalised ?? false;

  /// Final recommendation score for [postId], when the page was ranked.
  double? feedScoreFor(String postId) => _installed?.scores[postId];

  /// Per-signal breakdown for [postId] — "Distance +28.4, Profession +25.0".
  /// Explainability surface for debugging and weight tuning.
  List<FeedSignalBreakdown> feedSignalsFor(String postId) =>
      _installed?.signals[postId] ?? const [];

  /// True when a newer ranking has been computed and is waiting to be shown.
  ///
  /// NOTHING RENDERS THIS. It used to drive a "New recommendations available"
  /// pill; that pill is gone, because the honest answer to "should I press
  /// this?" was always yes, which is an interruption rather than a choice.
  /// The ranking now lands on its own at a moment when nothing the reader is
  /// looking at can move — see [setFeedEngaged] and [setDiscoverVisible]. What
  /// did NOT change is the reason it waits: a feed that reorganises itself
  /// while someone reads it is the behaviour this mechanism exists to prevent.
  bool get hasPendingFeed => _pending != null;

  /// How many listings in the waiting ranking are ones the reader has not seen
  /// and did not write. Diagnostic and telemetry only: nothing user-facing is
  /// keyed off the number, and whether a ranking is held at all is decided by
  /// [_worthOffering], not by this count.
  int get pendingFeedNewPostCount {
    final next = _pending;
    final current = _installed;
    if (next == null) return 0;
    if (current == null) return next.posts.length;
    return next.newPostCountSince(current, excludingAuthor: _viewerUserId);
  }

  /// Whether a rebuild that may not be installed is worth interrupting the
  /// reader for at all.
  ///
  /// THREE THINGS A BANNER MUST EARN
  /// ------------------------------
  /// 1. **It must come from the engine.** Help24 does not show every post, it
  ///    recommends — so only the recommendation engine may claim to have
  ///    recommendations. A chronological fallback page has no such claim to
  ///    make, and during a ranking outage the calm feed is the right feed.
  /// 2. **The listings must be new.** A pure re-ranking of posts the reader has
  ///    already scrolled past is not news; offering it produces a prompt that
  ///    rearranges familiar cards, which is precisely what teaches people to
  ///    ignore prompts.
  /// 3. **They must not be the reader's own.** The author watched the post being
  ///    written and it was spliced to the top of their feed as they saved it.
  ///    Announcing it back to them is the app reporting their own action to them
  ///    as an event — the single most-reported instance of Help24 feeling
  ///    unaware of what its user just did.
  ///
  /// Everything that fails these is still COMPUTED, still remembered for the
  /// query it answers, and still installed the moment installing is free (a tab
  /// switch away, a pull to refresh). It simply never interrupts.
  bool _worthOffering(FeedSnapshot next) {
    final current = _installed;
    if (current == null) return false;
    if (!next.isRanked) return false;

    final fromOthers =
        next.newPostCountSince(current, excludingAuthor: _viewerUserId);
    if (fromOthers > 0) return true;

    // Nothing new from anyone else. If the only arrival is the reader's own
    // listing, that is the end of it — checked BEFORE the placeholder rule
    // below, so publishing a post can never become the reason a banner appears,
    // whatever happens to be on screen at the time.
    if (next.newPostCountSince(current) > 0) return false;

    // A pure re-ranking. Worth offering only when what is on screen is not a
    // ranking at all — a page read off the disk, or another tab's re-scoped.
    // Replacing one of those is an upgrade rather than a rearrangement, and
    // without this the launch ranking that overran the splash deadline would be
    // computed, held, found to contain nothing new, and silently discarded —
    // leaving the reader on the chronological stand-in indefinitely.
    return current.fromCache;
  }

  /// Show the waiting ranking. Called by pull-to-refresh, and by the two
  /// moments where the swap is free: the reader returning to the top of the
  /// feed, and Discover ceasing to be the visible tab.
  void applyPendingFeed() {
    final next = _pending;
    if (next == null) return;
    _pending = null;
    _install(next);
    notifyListeners();
  }

  /// Discard the waiting ranking without showing it. Used when a newer, more
  /// authoritative load supersedes it.
  void _dropPendingFeed() => _pending = null;

  /// Tell the provider whether Discover is the tab in front of the user.
  ///
  /// A ranking that lands while they are reading Messages can just be installed:
  /// nothing is on screen to disturb, so the refresh is free and invisible.
  /// This is most of what "the user should hardly see the rebuild" means in
  /// practice.
  void setDiscoverVisible(bool visible) {
    if (_discoverVisible == visible) return;
    _discoverVisible = visible;
    // Leaving Discover is the ideal moment to cash in anything that was waiting.
    if (!visible && _pending != null) {
      // Nobody is reading it any more, so nothing can be disturbed by the swap.
      _readerEngaged = false;
      applyPendingFeed();
    }
  }

  /// Record that the signed-in user's profile or profession changed, which is
  /// one of the things that legitimately changes what should be recommended.
  ///
  /// Rebuilds quietly and OFFERS the result — a profile edit is not a request
  /// to have the feed reorganised underneath the screen you are on.
  void markProfileChanged() {
    _profileRevision++;
    unawaited(maybeRefreshFeed());
  }

  AppProvider({ThemePreference initialTheme = ThemePreference.system})
      : _themePreference = initialTheme {
    // A second one of these in a launch trace means the provider tree was
    // rebuilt, which throws away the launch feed and starts it again.
    debugPrint('[LAUNCH] +${LaunchSequence.sinceStart}ms AppProvider created');
    SessionScope.instance.register(this);
    _loadInitialData();
  }

  /// Destroy everything derived from the signed-in user.
  ///
  /// Synchronous by contract: it runs before the identity provider signs out,
  /// so no frame can paint the previous account's data during the transition.
  /// Posts, jobs and urgent posts are public marketplace data and deliberately
  /// survive — clearing them would blank the feed on every sign-out for no
  /// privacy gain.
  @override
  void resetForSignOut() {
    _chatStoreSubscription?.cancel();
    _chatStoreSubscription = null;
    _conversationReload?.cancel();
    ChatSync.instance.firstLoadError.removeListener(_onFirstChatLoadError);
    ChatSync.instance.stop();
    _conversationsUserId = '';
    _conversationsSubscribedUserId = '';
    _errors.clear(AppFeature.messages);
    _conversations = [];
    _isLoadingConversations = false;
    _appliedPostIds = {};
    _appliedUid = '';
    _appliedKnownFor = '';
    _appliedLoadGen++;
    _appliedDuringLoad.clear();
    _archivedPostIds = const {};
    _createdPosts = const [];
    _editedPosts = const {};
    _activeChatId = null;
    _warmedAvatarUrls.clear();
    _errors.clearAll();
    // Personalisation is per-account: the outgoing user's profession, affinity
    // and queued behavioural events must not follow them out. Posts stay (they
    // are public marketplace data) but the ranking that shaped them does not.
    _viewerUserId = null;
    _viewerLatitude = null;
    _viewerLongitude = null;
    _profileRevision = 0;
    // The ranking itself is dropped, not just its metadata: it was computed for
    // an account that is no longer signed in. `_posts` deliberately survives —
    // the posts are public marketplace data and blanking Discover on sign-out
    // buys no privacy — but they are now an unranked list, which is what having
    // no installed snapshot means.
    _installed = null;
    _pending = null;
    _snapshotsByQuery.clear();
    _readerEngaged = false;
    InteractionTracker.instance.setUser(null);
    // The filters themselves are dropped: a search someone else assembled must
    // not still be narrowing Discover for whoever signs in next. Their stored
    // history stays on disk under their own uid — signing back in restores it,
    // and a different account reads a different key and finds nothing.
    _selectedCategories = {};
    _selectedCity = '';
    _selectedArea = '';
    _priceRange = const RangeValues(
      FilterSelection.priceFloor,
      FilterSelection.priceCeiling,
    );
    _selectedUrgency = null;
    _searchQuery = '';
    FilterHistoryService.instance.clearForSignOut();
    notifyListeners();
  }

  /// Load initial data from Supabase (conversations loaded when Messages screen opens with user id)
  ///
  /// Discover is deliberately NOT loaded here. Its first ranking waits for
  /// [setViewer] so it can be computed for the right person, from the right
  /// place, ONCE — see [_viewerGrace]. Loading it now would rank anonymously,
  /// paint, and then re-rank a second later when the restored session resolves,
  /// which is the cold-start reshuffle users were reporting.
  Future<void> _loadInitialData() async {
    // Disk first, and NOT awaited by anything else: the last feed we had is on
    // screen within a frame or two of the widget tree building, long before the
    // viewer identity resolves and the first ranking is even requested. A warm
    // launch therefore shows posts, not skeletons.
    unawaited(_hydrateFromCache());
    unawaited(_openWithLaunchRanking());
    // Keeps the Discover header's Urgent count live across refresh/reconnect.
    await loadUrgentPosts();
  }

  /// Open on the ranking that was computed while the splash was still up.
  ///
  /// THE SEQUENCING THIS FIXES
  /// -------------------------
  /// The first ranking used to be requested from HomeScreen's post-frame
  /// callback, after auth restored and the location provider had read its prefs
  /// — a second or more after Discover was already on screen. Whatever it
  /// returned therefore arrived on a reader, and because a viewer change
  /// replaces the visible feed, it rearranged the cards under their thumb. The
  /// 900 ms grace timer made it worse on slow starts: it gave up waiting and
  /// ranked ANONYMOUSLY, so the sequence was a pre-identity page, then the real
  /// one, then a scroll position nobody chose.
  ///
  /// StartupPrefetch resolves the restored uid and the stored coordinates
  /// without a widget tree, so the ranked request goes out during the splash.
  /// This adopts BOTH the page and the identity it was computed under, which is
  /// what makes HomeScreen's later `setViewer` recognise it has nothing to do.
  ///
  /// Falls back to the old path on every failure: no prefetch (widget tests), a
  /// dead network, or a viewer that resolved elsewhere first.
  Future<void> _openWithLaunchRanking() async {
    final pending = StartupPrefetch.takeFeed();
    if (pending == null) {
      _armViewerGrace();
      return;
    }
    unawaited(_paintEarlyPageIfRankingIsSlow(pending));
    StartupFeed? startup;
    try {
      startup = await pending;
    } catch (e) {
      debugPrint('[AppProvider] launch ranking unavailable: $e');
    }

    // A live load already owns the feed — a tab, a filter, an explicit refresh.
    // Whatever the splash computed answers a question nobody is asking now.
    if (_postsRequestSeq > 0) return;
    // The viewer resolved to someone other than the person this was ranked for
    // (a sign-in during startup). Their feed is not this one.
    if (_viewerResolved &&
        !StartupPrefetch.answers(
          userId: _viewerUserId,
          latitude: _viewerLatitude,
          longitude: _viewerLongitude,
        )) {
      return;
    }

    if (startup == null || startup.result.items.isEmpty) {
      // Nothing usable. If setViewer already deferred to this request, the load
      // is now ours to issue; otherwise leave it to the identity path, which
      // still has a viewer to wait for.
      if (_viewerResolved) {
        unawaited(loadPosts(reason: FeedInvalidation.explicit));
        } else {
        _armViewerGrace();
      }
      return;
    }

    final viewer = startup.viewer;
    _viewerUserId = viewer.userId;
    _viewerLatitude = viewer.latitude;
    _viewerLongitude = viewer.longitude;
    InteractionTracker.instance.setUser(viewer.userId);
    _viewerResolved = true;
    _viewerGraceTimer?.cancel();
    _viewerGraceTimer = null;

    final snapshot = FeedSnapshot.fromResult(
      startup.result,
      identity: _identityFor(FeedScope.all, const PostFilters()),
      generatedAt: DateTime.now(),
    );
    if (_isDefaultQuery) {
      // Normally this installs unconditionally, because the splash is still up
      // and rule 2 of [FeedArrival] makes the install unseeable. It goes through
      // the arrival check anyway for the one launch that overruns the deadline:
      // a ranker cold enough to answer after Discover is already on screen must
      // not be allowed to rearrange a feed somebody has started reading just
      // because it happens to be the launch request.
      if (_shouldInstall(snapshot, FeedInvalidation.expired)) {
        _install(snapshot);
      } else if (_worthOffering(snapshot)) {
        _pending = snapshot;
      }
      _remember(snapshot);
      unawaited(CacheService.savePosts(snapshot.posts));
    } else {
      // The user changed the question before the splash answered. Keep the page
      // for when they come back to it; do not put it on screen.
      _remember(snapshot);
    }
    _warmPostMedia(snapshot.posts);
    // Spend what is left of the splash's own deadline decoding the photos of
    // the cards the user is about to open onto, so Discover arrives whole
    // rather than arriving and then filling in.
    if (_isDefaultQuery) await _precacheFirstScreen(snapshot.posts);
    // The launch feed is what it is going to be. Hand over.
    LaunchSequence.markFeedFinal();
    notifyListeners();
    unawaited(_warmOtherScopes());
  }

  /// How long the launch waits for a RANKED page before falling back to the
  /// chronological one it already has in hand.
  ///
  /// The ranking backend sleeps when idle, and the client's own timeout is eight
  /// seconds — so the first launch of the day could mean the splash sitting on
  /// its full deadline over a page the app had already fetched and was holding
  /// in memory. Whatever this installs lands BEHIND the splash and becomes what
  /// the deadline hands over, so the fallback is a page the user opens on rather
  /// than a page that appears in front of them.
  ///
  /// Set just SHORT of [LaunchSequence.deadline] rather than well short of it.
  /// At 1200ms it gave up far too early: a ranking that was going to arrive at
  /// 1.5s had its result pre-empted by a chronological page at 1.2s, for no gain
  /// whatsoever — the splash was going to keep holding either way, so nobody was
  /// waiting on the stand-in. The only moment this page is worth painting is
  /// when the launch is genuinely about to stop waiting.
  static const Duration _rankingPatience = Duration(milliseconds: 2600);

  /// Put the chronological launch page on screen if ranking is taking too long.
  ///
  /// Installed as a PLACEHOLDER, which is the whole reason this is safe: it can
  /// never be the evidence behind "No posts found", and the ranked page replaces
  /// it outright the moment it lands — while the splash is up that replacement
  /// is unseeable, and after it [FeedArrival] decides like it would for any
  /// other arrival. Nothing is painted at all when the disk cache already filled
  /// the screen, when the user has changed the question, or when ranking simply
  /// arrives first.
  Future<void> _paintEarlyPageIfRankingIsSlow(Future<StartupFeed?> ranking) async {
    final early = StartupPrefetch.earlyPosts;
    if (early == null) return;
    var ranked = false;
    unawaited(ranking.then((_) => ranked = true, onError: (_) => ranked = true));

    List<PostModel>? posts;
    try {
      posts = await early;
    } catch (_) {
      return;
    }
    if (posts == null || posts.isEmpty) return;
    await Future<void>.delayed(_rankingPatience);
    if (ranked ||
        _installed != null ||
        _postsRequestSeq > 0 ||
        !_isDefaultQuery) {
      return;
    }
    debugPrint('[FEED] ranking still out at ${_rankingPatience.inMilliseconds}ms '
        '- showing the chronological page meanwhile');
    _install(FeedSnapshot(
      posts: posts,
      source: FeedSource.fallback,
      identity: _identityFor(FeedScope.all, const PostFilters()),
      // Born expired, like every other placeholder: it was never ranked for
      // this viewer, so anything that considers refreshing should rebuild.
      generatedAt: DateTime.now().subtract(FeedSnapshot.ttl),
      fromCache: true,
    ));
    _warmPostMedia(posts);
    notifyListeners();
  }

  /// Rank the tabs nobody is looking at yet.
  ///
  /// Requests and Offers are the same corpus the All page just ranked, but the
  /// server applies the scope as a hard constraint, so a scoped page is not
  /// something the client can derive — it can only approximate it by filtering
  /// (which is what [_seedFor] does when this has not landed yet).
  /// Computing them at launch, while Discover is showing All, is what makes the
  /// first tap on either tab instant instead of a shimmer.
  ///
  /// Silent and best-effort: two requests, no UI, no errors, nothing installed.
  Future<void> _warmOtherScopes() async {
    if (!_isDefaultQuery) return;
    // Jobs is warmed here now rather than fetched into a corpus of its own.
    // The launch used to issue a whole second jobs feed — plus a jobs read in
    // StartupPrefetch — whose only reader was the Jobs TAB, and that tab became
    // a scope pill in Discover. So the request was being made on every cold
    // start and every refresh, and its answer was thrown away. Same work, same
    // count, pointed at the pill that actually exists.
    for (final scope in const [
      FeedScope.requests,
      FeedScope.offers,
      FeedScope.jobs,
    ]) {
      final identity = _identityFor(scope, const PostFilters());
      if (_snapshotsByQuery.containsKey(identity.queryKey)) continue;
      try {
        final result = await FeedService.fetchFeed(
          userId: _viewerUserId,
          latitude: _viewerLatitude,
          longitude: _viewerLongitude,
          scope: scope,
          filters: const PostFilters(),
        );
        if (result.items.isEmpty) continue;
        // Re-checked across the await: the user may have signed in or filtered
        // while this ran, which would make the page answer nothing.
        if (!identity.answersSameQuestionAs(_identityFor(scope, const PostFilters()))) {
          continue;
        }
        // The filter sheet's vocabulary is fed from every page that arrives,
        // not just the one on screen. It used to be fed by the jobs corpus as
        // its second source; warming the scopes replaces that with three, so a
        // typed profession resolves against the whole marketplace rather than
        // against whichever page the user is currently looking at.
        _rememberCategoryNames(result.items.map((p) => p.category.name));
        _remember(FeedSnapshot.fromResult(
          result,
          identity: identity,
          generatedAt: DateTime.now(),
        ));
      } catch (e) {
        debugPrint('[FEED] warm ${scope.wire} skipped ($e)');
      }
    }
  }

  /// The backstop for a launch where the ranking prefetch never ran or failed.
  void _armViewerGrace() {
    if (_viewerResolved || _viewerGraceTimer != null) return;
    _viewerGraceTimer = Timer(_viewerGrace, () {
      if (_viewerResolved) return;
      _viewerResolved = true;
      unawaited(loadPosts(reason: FeedInvalidation.explicit));
    });
  }

  /// The query every cold start begins on: All tab, no search, no filters.
  ///
  /// The disk cache holds exactly this page and nothing else (see [loadPosts]),
  /// so it is only ever written and read as an answer to this one question.
  /// Caching a filtered page would mean the next cold start opened on someone's
  /// leftover "plumbing in Kilimani" as though it were the marketplace.
  static final String _defaultQueryKey =
      FeedIdentity.describeQuery(FeedScope.all, const PostFilters());

  bool get _isDefaultQuery =>
      FeedIdentity.describeQuery(_scopeForFilter, _currentFilters) ==
          _defaultQueryKey;

  /// Search box empty and no explicit filters — the Jobs tab's equivalent of
  /// [_isDefaultQuery] (it has one scope, so the Discover tab selection is not
  /// part of its question).
  bool get _isUnfilteredQuery => _searchQuery.isEmpty && !hasActiveFilters;

  /// Persist the feed for the next cold start — but only when what is in memory
  /// IS what a cold start opens on.
  ///
  /// Every write goes through these two so the rule cannot be forgotten at one
  /// of the five call sites. Caching a filtered, searched or tab-scoped list
  /// would hydrate the next launch with an answer to a question nobody asked,
  /// and the user would open the app on a marketplace that looked like their
  /// last search.
  void _cachePostsIfDefault() {
    if (!_isDefaultQuery || _posts.isEmpty) return;
    unawaited(CacheService.savePosts(_posts));
  }


  /// Put the last known feed on screen while the live one is computed.
  ///
  /// Installed as a PLACEHOLDER ([FeedSnapshot.fromCache]), which has two
  /// consequences that matter: it can never be mistaken for evidence that the
  /// marketplace is empty, and the first real snapshot replaces it outright
  /// instead of being held back behind a "New recommendations" prompt — nobody
  /// is attached to the order of a page we read off the disk.
  ///
  /// Silent on every failure. A cache miss simply leaves the screen in
  /// [FeedPresentation.loading], which is where a fresh install belongs.
  Future<void> _hydrateFromCache() async {
    if (_installed != null) return;
    final cached = await CacheService.loadPosts();
    // Re-checked across the await: a live load, a sign-in or a filter change may
    // have overtaken the disk read, and disk data must never win against any of
    // them.
    if (cached.isEmpty || _installed != null || !_isDefaultQuery) return;
    _install(FeedSnapshot(
      posts: cached,
      source: FeedSource.fallback,
      identity: _identityFor(FeedScope.all, const PostFilters()),
      // Born expired: these posts were never ranked for this viewer, so the very
      // next thing that considers refreshing should rebuild rather than wait out
      // a ten-minute TTL.
      generatedAt: DateTime.now().subtract(FeedSnapshot.ttl),
      fromCache: true,
    ));
    // These posts came off disk, so their photos are almost certainly on disk
    // too — this is the read that turns "cards now, photos a moment later" into
    // one arrival on a reopened app. The first screenful is AWAITED (briefly,
    // and only against the splash's own remaining budget) so the cards and
    // their photos reach the screen in the same notify; the rest is warmed
    // behind them.
    _warmPostMedia(cached);
    await _precacheFirstScreen(cached);
    notifyListeners();

  }

  /// Refresh all data.
  ///
  /// [reason] is what Discover is told about the feed half of it, and it
  /// matters: the caller knows whether a person asked for this. The reconnect
  /// handler passes [FeedInvalidation.reconnected] so a connection coming back
  /// rebuilds quietly and offers, rather than replacing a feed somebody is
  /// reading because the radio changed state.
  Future<void> refreshAll({
    FeedInvalidation reason = FeedInvalidation.explicit,
  }) async {
    await Future.wait([
      loadPosts(reason: reason),
      loadUrgentPosts(force: true),
    ]);
  }

  /// The conditions a feed request would be issued under right now.
  FeedIdentity _identityFor(FeedScope scope, PostFilters filters) => FeedIdentity.of(
        userId: _viewerUserId,
        latitude: _viewerLatitude,
        longitude: _viewerLongitude,
        profileRevision: _profileRevision,
        scope: scope,
        filters: filters,
      );

  /// The explicit filters currently in force. One definition, so the ranked
  /// request, the fallback query and the snapshot identity cannot disagree
  /// about what was asked for.
  PostFilters get _currentFilters => PostFilters(
        searchQuery: _searchQuery.isNotEmpty ? _searchQuery : null,
        categories:
            _selectedCategories.isNotEmpty ? _selectedCategories.toList() : null,
        city: _selectedCity.isNotEmpty ? _selectedCity : null,
        area: _selectedArea.isNotEmpty ? _selectedArea : null,
        urgency: _selectedUrgency?.name,
        minPrice:
            _priceRange.start > FilterSelection.priceFloor ? _priceRange.start : null,
        maxPrice:
            _priceRange.end < FilterSelection.priceCeiling ? _priceRange.end : null,
        // No `difficulty`. See the filter-state declaration: the client stopped
        // asking, so it has nothing truthful to send, and every value it used
        // to send was either the whole corpus or none of it.
      );

  /// Rebuild the feed IF something that feeds the ranking actually changed.
  ///
  /// This is the automatic path — app resume, a location update, a profile
  /// edit, the snapshot ageing out. It never disturbs the screen: whatever it
  /// computes is held as pending and installed silently at the next moment
  /// nothing on screen can be disturbed.
  ///
  /// Cheap to call as often as you like: with nothing changed and a fresh
  /// snapshot it issues no request at all.
  Future<void> maybeRefreshFeed() async {
    final installed = _installed;
    if (installed == null) {
      // Nothing on screen yet — this is a first load, not a refresh.
      if (_viewerResolved) await loadPosts(reason: FeedInvalidation.explicit);
      return;
    }
    final next = _identityFor(_scopeForFilter, _currentFilters);
    var reason = installed.identity.invalidationFrom(next);
    if (reason.isNone && installed.isExpiredAt(DateTime.now())) {
      reason = FeedInvalidation.expired;
    }
    if (reason.isNone) return;
    await loadPosts(reason: reason);
  }

  // ==================== POSTS ====================

  /// Compute a Discover ranking and decide whether the user gets to see it.
  ///
  /// THE ONE RULE
  /// ------------
  /// Ranking happens off-screen and finishes before anything is presented.
  /// Whether the result reaches the screen depends entirely on [reason]:
  ///
  ///   * the user did something (refresh, filter, tab, sign-in) → install it,
  ///     because they are waiting for exactly this;
  ///   * the app noticed something (moved, profile edited, snapshot aged) →
  ///     compute it, hold it, and let it land silently once the reader is back
  ///     at the top of the feed or has left Discover.
  ///
  /// The second case is the whole point. A better feed is not a licence to
  /// reorganise a screen someone is reading.
  ///
  /// When offline: keeps the installed ranking, does not clear it or spin.
  Future<void> loadPosts({FeedInvalidation reason = FeedInvalidation.explicit}) async {
    final seq = ++_postsRequestSeq;
    final scope = _scopeForFilter;
    final filters = _currentFilters;
    final identity = _identityFor(scope, filters);

    // Only show a spinner when there is genuinely nothing to look at — not even
    // the on-disk placeholder. A background rebuild must be completely invisible
    // until it has something to offer.
    //
    // Note this is NOT what drives the skeletons any more: an empty Discover
    // with no request in flight already resolves to FeedPresentation.loading. It
    // survives as the "this load has nothing behind it" flag that decides
    // whether a failure is the user's problem.
    final firstPaint = _installed == null;
    if (firstPaint) {
      _isLoadingPosts = true;
      _errors.clear(AppFeature.discover);
      notifyListeners();
    }

    try {
      // The splash-time chronological read (take-once), used here as the ranked
      // request's fallback so a warm result still saves a round trip on the one
      // path that needs it: a backend too cold to rank. Painting it is the
      // launch path's decision, not this one's, and it is bounded — see
      // [_paintEarlyPageIfRankingIsSlow], which installs it as a placeholder
      // only when ranking has already kept the screen on shimmer too long.
      final prefetch = StartupPrefetch.takePosts();
      final usablePrefetch = prefetch != null &&
              !hasActiveFilters &&
              _searchQuery.isEmpty &&
              _selectedFilter == 'All'
          ? prefetch
          : null;

      final results = await Connectivity().checkConnectivity();
      final offline = results.isEmpty || results.every((r) => r == ConnectivityResult.none);
      if (offline) {
        // Offline is not a reason to change what is on screen. Only hydrate
        // from disk when there is nothing there at all.
        if (firstPaint) {
          final cached = await CacheService.loadPosts();
          if (cached.isNotEmpty && seq == _postsRequestSeq) {
            _install(FeedSnapshot(
              posts: cached,
              source: FeedSource.fallback,
              identity: identity,
              // Born expired. These posts were never ranked for this viewer —
              // they are the last thing we happened to have on disk — so the
              // first thing that wakes the app after connectivity returns
              // should rebuild rather than wait out a ten-minute TTL.
              generatedAt: DateTime.now().subtract(FeedSnapshot.ttl),
              // Disk, therefore a placeholder — same as [_hydrateFromCache].
              // Without this the offline feed would count as an answer, so a
              // reconnect would offer its replacement behind a "New
              // recommendations" prompt instead of simply landing, and an old
              // cached page could stand behind "No posts found".
              fromCache: true,
            ));
          }
        }
        if (seq == _postsRequestSeq) {
          _isLoadingPosts = false;
          notifyListeners();
        }
        return;
      }

      // The ranked feed. On any failure — cold backend, timeout, 5xx — this
      // degrades inside FeedService to the exact `created_at DESC` Supabase
      // query the app used before the engine existed, so ranking can never be
      // the reason Discover is empty.
      var result = await FeedService.fetchFeed(
        userId: _viewerUserId,
        latitude: _viewerLatitude,
        longitude: _viewerLongitude,
        scope: scope,
        filters: filters,
        warmFallback: usablePrefetch,
      );

      // A newer load started while this one was in flight — drop it rather than
      // letting a stale page overwrite a fresh one.
      if (seq != _postsRequestSeq) return;

      // LOOK TWICE BEFORE SAYING THE MARKETPLACE IS EMPTY.
      //
      // Zero rows is the one result that changes what the app TELLS someone,
      // and it is reachable without anything being wrong: a warm fallback that
      // resolved to an empty list is indistinguishable, at this point, from a
      // query that genuinely matched nothing. FeedService already re-checks an
      // empty RANKED page against the database; this closes the same hole on
      // every other path, at the cost of one read on the only path where the
      // answer is "there is nothing here".
      if (result.items.isEmpty) {
        debugPrint('[FEED] empty page for "${identity.queryKey}" - confirming');
        final confirmation =
            await PostService.fetchPosts(filters: filters.forScope(scope));
        if (seq != _postsRequestSeq) return;
        if (confirmation.isNotEmpty) {
          result = FeedResult<PostModel>(
            items: confirmation,
            source: FeedSource.fallback,
          );
        }
      }

      final snapshot = FeedSnapshot.fromResult(
        result,
        identity: identity,
        generatedAt: DateTime.now(),
      );
      _remember(snapshot);

      // The request answered, so whatever failure was on screen is over.
      _errors.clear(AppFeature.discover);

      if (_shouldInstall(snapshot, reason)) {
        _dropPendingFeed();
        _install(snapshot);
      } else if (_worthOffering(snapshot)) {
        _pending = snapshot;
        debugPrint('[FEED] rebuild held (${reason.name}) - offering it instead');
      } else {
        // Computed, remembered, and deliberately silent: it is a re-ranking of
        // posts already on screen, or the only thing new in it is the reader's
        // own listing. Either way there is nothing to tell them. It stays in
        // `_snapshotsByQuery` and lands free the next time installing costs
        // nothing.
        _dropPendingFeed();
        debugPrint('[FEED] rebuild held (${reason.name}) - nothing to announce');
      }

      // Written from the SNAPSHOT, not from `_posts` — this page may have been
      // held back as `_pending` rather than installed, and the freshest full
      // page is still the right thing for the next cold start to open on.
      // Gated by the same default-page rule as _cachePostsIfDefault, keyed off
      // the identity this request was actually issued under.
      if (snapshot.posts.isNotEmpty && identity.queryKey == _defaultQueryKey) {
        await CacheService.savePosts(snapshot.posts);
      }
    } catch (e) {
      if (seq != _postsRequestSeq) return;
      // A background rebuild that fails is not the user's problem: they are
      // reading a perfectly good feed. Failure is reported only when nothing on
      // screen actually answers the question being asked — which includes the
      // case where a placeholder or another tab's page is showing, since neither
      // is an answer to this one.
      if (!_hasAnswerForCurrentQuery) {
        _errors.set(
            AppFeature.discover, ErrorMapper.toMessage(e, context: ErrorContext.loadFeed));
      }
      debugPrint('[AppProvider] loadPosts failed (${reason.name}): $e');
    } finally {
      // Only the newest request owns the loading flag: an outdated response
      // must not clear a spinner that belongs to a load still running.
      if (seq == _postsRequestSeq) {
        // Author avatars AND cover photos start caching with the feed, so a
        // card renders complete rather than rendering and then filling in.
        _warmPostMedia(_posts);
        _isLoadingPosts = false;
        // Whatever this load decided — a page, an offline cache read, a failure
        // — the launch now knows what it is going to show. Idempotent, so the
        // launch that got here through a degradation path hands over as quickly
        // as the one that got here through the ranked path, instead of waiting
        // out the deadline on top of whatever already went wrong.
        LaunchSequence.markFeedFinal();
        notifyListeners();
      }
    }
  }

  /// Whether [next] may replace what is on screen right now.
  ///
  /// Five ways to earn it, in the order they are checked:
  ///   1. nothing is on screen yet — there is nothing to disturb;
  ///   2. the splash is still up — Discover has not been shown to anyone, so
  ///      the launch may settle through as many installs as it needs and the
  ///      user meets only the last of them;
  ///   3. the user asked (refresh, filter, tab, account change, app upgrade);
  ///   4. Discover is not the visible tab — the swap is literally unseeable;
  ///   5. the new ranking does not visibly differ — installing it moves nothing,
  ///      so holding it back would only produce a prompt that does nothing.
  ///
  /// Rule 5 is what keeps the list stable. Most background rebuilds return the
  /// same order (the server's ranking clock is bucketed for exactly this
  /// reason), and re-keying the feed for a ranking that moves nothing costs a
  /// rebuild and buys the reader nothing.
  bool _shouldInstall(FeedSnapshot next, FeedInvalidation reason) {
    final current = _installed;
    return FeedArrival.installs(
      hasVisibleFeed: current != null,
      launchInProgress: LaunchSequence.isHoldingSplash,
      visibleIsPlaceholder: current?.fromCache ?? false,
      readerEngaged: _readerEngaged,
      discoverVisible: _discoverVisible,
      reason: reason,
      gainsCoordinates: current != null &&
          !current.identity.hasCoordinates &&
          next.identity.hasCoordinates,
      differsVisibly: current != null && next.differsVisiblyFrom(current),
    );
  }

  /// Tell the provider whether the reader has scrolled away from the top of the
  /// feed. Driven by Discover's scroll controller.
  ///
  /// Nothing here re-ranks anything; it decides whether a ranking that has
  /// ALREADY been computed is allowed to land unannounced. See [_shouldInstall].
  void setFeedEngaged(bool engaged) {
    if (_readerEngaged == engaged) return;
    _readerEngaged = engaged;

    // RETURNING TO THE TOP IS THE MOMENT THE SWAP BECOMES FREE — SO TAKE IT.
    //
    // This used to do nothing but record the flag, because a prompt was on
    // screen and applying the ranking was the reader's decision. Ranking is
    // Help24's job, not something to delegate to the person browsing: the
    // prompt asked them to manage a system they cannot see, and the honest
    // answer to "should I press this?" was always yes.
    //
    // The stability contract is unchanged and is the reason this is safe. A
    // rebuild still never lands under a reader: `engaged` is false only when
    // they are back at the head of the list, where nothing they are looking at
    // can move. The other free moment — leaving Discover entirely — is already
    // taken by [setDiscoverVisible].
    //
    // Deferred by a microtask because this is driven by a scroll notification,
    // and `_install` tears down and rebuilds the list; doing that inside the
    // notification is how a scroll ends in a stutter.
    if (!engaged && _pending != null) {
      Future.microtask(() {
        // Re-checked: the reader may have scrolled away again, or a load may
        // have superseded the pending page, in the time it took to get here.
        if (_readerEngaged || _pending == null) return;
        applyPendingFeed();
      });
    }
  }

  /// Keep [snapshot] for the question it answers, so coming back to that tab is
  /// instant. Placeholders are never remembered — a page read off the disk or
  /// filtered out of another tab is not an answer to anything.
  void _remember(FeedSnapshot snapshot) {
    if (snapshot.fromCache || snapshot.posts.isEmpty) return;
    final key = snapshot.identity.queryKey;
    _snapshotsByQuery.remove(key); // re-insert so iteration order is recency
    _snapshotsByQuery[key] = snapshot;
    while (_snapshotsByQuery.length > _rememberedQueries) {
      _snapshotsByQuery.remove(_snapshotsByQuery.keys.first);
    }
  }

  /// Put the remembered ranking for [identity] on screen, if we have one.
  ///
  /// Returns true when it did, meaning NO request is needed: the question has
  /// already been answered and the answer is still good.
  ///
  /// WHY THIS IS SHARED WITH THE FILTER PATH
  /// ---------------------------------------
  /// Measured on the S20+ against production: one filter apply is one request
  /// and costs ~1.8 s on the wire (parse 1 ms) — the client was never issuing
  /// duplicates, the round trip simply IS the wait. So the only way to make
  /// filtering feel fast is to not make the round trip when the answer is
  /// already in hand.
  ///
  /// A tab switch already did this. A filter apply did not, so re-applying a
  /// filter from the Recent row — which is precisely "ask the question I asked
  /// a minute ago" — paid full price, and so did clearing filters, even though
  /// the default ranking is the one page guaranteed to be remembered.
  bool _installRemembered(FeedIdentity identity) {
    final remembered = _rememberedFor(identity);
    if (remembered == null) return false;
    // Nothing is fetched on this path, so the sequence has to be advanced by
    // hand: a load still in flight for the question we just left would
    // otherwise pass its own freshness check and install the PREVIOUS page
    // over this one.
    ++_postsRequestSeq;
    _isLoadingPosts = false;
    _install(remembered);
    notifyListeners();
    // Fresh enough to be the answer, so nothing else is asked for. A page older
    // than the server's own ranking bucket is rebuilt quietly and OFFERED — the
    // user asked to see this page, not to have it re-sorted a second after it
    // appeared.
    if (remembered.isExpiredAt(DateTime.now())) {
      unawaited(loadPosts(reason: FeedInvalidation.expired));
    }
    return true;
  }

  /// The remembered ranking for [identity], if it still answers that question.
  FeedSnapshot? _rememberedFor(FeedIdentity identity) {
    final snapshot = _snapshotsByQuery[identity.queryKey];
    if (snapshot == null) return null;
    if (!snapshot.identity.answersSameQuestionAs(identity)) {
      _snapshotsByQuery.remove(identity.queryKey);
      return null;
    }
    return snapshot;
  }

  /// The visible feed, re-scoped for [scope] — the instant stand-in for a tab
  /// that has never been fetched. See [FeedSnapshot.rescopedFor].
  ///
  /// This is exactly what [filteredPosts] has always rendered on a tab switch;
  /// the difference is that it now arrives as a SNAPSHOT, so Discover reads it
  /// as content instead of falling through to skeletons with an empty list.
  FeedSnapshot? _seedFor(FeedScope scope, FeedIdentity identity) =>
      (_installed ?? _snapshotsByQuery[_defaultQueryKey])
          ?.rescopedFor(scope, identity);

  /// Make [snapshot] the ranking on screen. The ONLY place a ranking is
  /// REPLACED.
  ///
  /// Bumps [_feedGeneration], which Discover keys its list on — so this is
  /// also the only thing that crossfades the feed and returns the reader to the
  /// top. Editing the posts inside a ranking is [_splice], which does neither.
  void _install(FeedSnapshot snapshot) {
    final previous = _installed;
    _installed = snapshot;
    _posts = [...snapshot.posts];
    _installSeq++;
    _loadMorePostsFailed = false;
    _rememberCategoryNames(snapshot.posts.map((p) => p.category.name));

    // THE GENERATION MEANS "WHAT THE READER IS LOOKING AT CHANGED" — NOTHING
    // ELSE.
    //
    // Discover keys its list on this, so bumping it tears the list down, builds
    // a new one and crossfades between them. That is right when the ranking
    // genuinely changed and wrong every other time, and it was being bumped
    // unconditionally.
    //
    // Which produced the launch blink, on a device trace that named it exactly:
    // the splash handed over on the disk cache at 3.0s, the ranked page arrived
    // at 5.6s holding THE SAME NINETEEN POSTS IN THE SAME ORDER — because the
    // disk cache is written from the previous session's ranked page — and
    // FeedArrival correctly let it install, precisely because it moved nothing.
    // Then this bumped the generation anyway and the entire feed crossfaded.
    // A blink with no information in it whatsoever.
    //
    // The predicate is deliberately the SAME one FeedArrival uses to decide
    // whether an arrival is free. That is the invariant that was missing: a
    // rebuild allowed in *because it moves nothing* must not then move
    // anything. When the two disagreed, the disagreement was visible.
    if (previous == null || snapshot.differsVisiblyFrom(previous)) {
      _feedGeneration++;
      // A genuinely fresh page is a fresh impression session. Re-arming it for
      // a page identical to the one already on screen would re-send every
      // impression the engine has already been told about.
      InteractionTracker.instance.resetImpressions();
    }

    debugPrint('[FEED_INSTALL] +${LaunchSequence.sinceStart}ms '
        'gen=$_feedGeneration source=${snapshot.source.name} '
        'placeholder=${snapshot.fromCache} posts=${snapshot.posts.length} '
        'splashUp=${LaunchSequence.isHoldingSplash}');
  }

  /// Edit the posts INSIDE the installed ranking, leaving the ranking itself
  /// alone.
  ///
  /// WHY THIS EXISTS AS A SEPARATE OPERATION
  /// --------------------------------------
  /// `_install` and "one card changed" are different events that were sharing
  /// one mechanism, badly. Local edits — an optimistic insert, an archive, an
  /// "Applied" badge — used to splice `_posts` directly and deliberately skip
  /// the generation bump, which was right: bumping it would crossfade the entire
  /// feed and lose the reader's scroll position because one card appeared.
  ///
  /// But they left `_installed` — the ranking OF RECORD — describing a feed that
  /// was no longer on screen. Every comparison downstream then reasoned about
  /// the wrong list, and the most visible consequence was the one users
  /// reported: publish a listing, and because `_installed` did not contain it,
  /// the next rebuild counted the author's own post as somebody else's new post
  /// and offered it back to them as "1 new post".
  ///
  /// So: both lists, always, through here. `_posts` stays the rendered list and
  /// `_installed` stays true, and the generation is deliberately untouched —
  /// nothing moved, so nothing should animate.
  void _splice(void Function(List<PostModel> posts) edit) {
    final next = [..._posts];
    edit(next);
    _posts = next;
    final installed = _installed;
    if (installed != null) _installed = installed.withPosts(next);
  }

  /// Append the next page of the feed on screen.
  ///
  /// Discover used to stop at the engine's first page — twenty posts, however
  /// many the marketplace held. This continues the SAME feed: the engine's
  /// ranked pages for the identity the head was ranked under, then every other
  /// browsable post newest-first ([FeedPager]). Called by Discover as the reader
  /// nears the end of the list; a no-op when nothing more exists, when a page is
  /// already in flight, or when the feed on screen no longer answers the
  /// question being asked (its replacement is on the way and brings its own
  /// cursor).
  ///
  /// Appending is an EDIT, not an install: the generation does not move, so the
  /// list keeps its scroll position and nothing crossfades.
  Future<void> loadMorePosts() async {
    final installed = _installed;
    final cursor = installed?.cursor;
    if (installed == null || cursor == null || _isLoadingMorePosts) return;
    final scope = _scopeForFilter;
    final filters = _currentFilters;
    if (installed.identity.queryKey != FeedIdentity.describeQuery(scope, filters)) {
      return;
    }

    final install = _installSeq;
    final identity = installed.identity;
    _isLoadingMorePosts = true;
    _loadMorePostsFailed = false;
    notifyListeners();
    final watch = Stopwatch()..start();
    try {
      final seen = {for (final p in _posts) p.id};
      final page = await (debugNextPage?.call(cursor, seen) ??
          FeedPager.next(
            cursor: cursor,
            seen: seen,
            // Ranked under the identity the HEAD was ranked under, not the live
            // one: a GPS update between pages must not splice a differently-ordered
            // ranking onto this one. The live identity moving is maybeRefreshFeed's
            // business.
            ranked: (n) => FeedService.fetchFeed(
              userId: identity.userId,
              latitude: identity.latitude,
              longitude: identity.longitude,
              scope: scope,
              filters: filters,
              page: n,
            ),
            probe: (after, limit) => PostService.probeFeedKeys(
              filters: filters.forScope(scope),
              after: after,
              limit: limit,
            ),
            hydrate: PostService.fetchFeedRowsByIds,
          ));
      // Replaced while this was in flight — the page belongs to a feed that is
      // no longer on screen.
      if (install != _installSeq) return;
      final current = _installed!;
      // Re-checked against what is on screen NOW: a splice (the reader's own
      // new post) may have landed while the page was in flight.
      final onScreen = {for (final p in _posts) p.id};
      final more = [
        for (final p in page.posts)
          if (!onScreen.contains(p.id)) p,
      ];
      _installed = current.appended(more, page.next);
      _posts = [..._installed!.posts];
      _remember(_installed!);
      _rememberCategoryNames(more.map((p) => p.category.name));
      _warmPostMedia(more);
      debugPrint('[FEED][PAGE] +${watch.elapsedMilliseconds}ms '
          'appended=${more.length} total=${_posts.length} next=${page.next}');
    } catch (e) {
      if (install == _installSeq) _loadMorePostsFailed = true;
      debugPrint('[FEED][PAGE] next page failed: $e');
    } finally {
      _isLoadingMorePosts = false;
      notifyListeners();
    }
  }

  /// Discover tab → the one scope definition (engine parameter AND fallback
  /// filters). See utils/feed_scope.dart.
  FeedScope get _scopeForFilter => FeedScope.fromDiscoverFilter(_selectedFilter);

  /// How many urgent requests one load fetches.
  ///
  /// ONE size for every caller. The Discover header used the default (5) and
  /// the Urgent screen asked for 20, and both wrote this same list — so the
  /// header's badge was showing a PAGE SIZE, not a count. With twelve urgent
  /// requests nearby it read 5, became 12 the moment you opened the screen, and
  /// dropped back to 5 on the next refresh. A number that changes because of
  /// where you navigated is worse than no number.
  ///
  /// 20 costs nothing in practice: the urgent window is one hour, so this list
  /// is almost always a handful of rows.
  static const int urgentPageSize = 20;


  /// Monotonic request id, so a slow urgent read cannot overwrite a fast later
  /// one — the same sequencing every other load here has.
  int _urgentRequestSeq = 0;

  /// When the urgent list last came back from the server.
  DateTime? _urgentLoadedAt;

  /// How recently an urgent load has to have completed for another one to be
  /// redundant.
  ///
  /// Two callers ask for this list during a single launch — the provider's own
  /// `_loadInitialData`, and Discover's post-frame callback, which adds the
  /// viewer's coordinates for proximity sorting. Both are legitimate; running
  /// both as full fetches is not. Inside this window the second caller re-sorts
  /// what the first one already fetched, which is all it actually wanted.
  static const Duration _urgentFreshness = Duration(seconds: 20);

  /// Load urgent posts for top banner.
  /// Prioritization: urgent -> nearest first -> newest fallback.
  ///
  /// [force] bypasses the freshness gate for a request the user actually made —
  /// pull-to-refresh, Retry, reconnect. Without it an explicit refresh inside
  /// the window would silently do nothing, which is the worse failure: the user
  /// asked, and the app pretended.
  Future<void> loadUrgentPosts({
    double? userLatitude,
    double? userLongitude,
    int limit = urgentPageSize,
    bool force = false,
  }) async {
    final loadedAt = _urgentLoadedAt;
    if (!force &&
        loadedAt != null &&
        _urgentPosts.isNotEmpty &&
        DateTime.now().difference(loadedAt) < _urgentFreshness) {
      // Fresh enough. Apply the caller's coordinates to the list we have and
      // stop — this path is what turns Discover's launch call from a second
      // round trip into a re-sort.
      final resorted = [..._urgentPosts];
      _sortUrgentByProximity(resorted, userLatitude, userLongitude);
      _urgentPosts = resorted;
      notifyListeners();
      return;
    }

    final seq = ++_urgentRequestSeq;
    // Only spin when there is nothing to look at. A refresh underneath a list
    // that is already on screen must not blank the header's count.
    if (_urgentPosts.isEmpty) {
      _isLoadingUrgentPosts = true;
      notifyListeners();
    }
    _errors.clear(AppFeature.urgent);
    try {
      // Splash-time prefetch (take-once; no filters apply to urgent posts).
      final prefetch = StartupPrefetch.takeUrgentPosts();
      if (prefetch != null) {
        final prefetched = await prefetch;
        if (seq != _urgentRequestSeq) return;
        if (prefetched != null) {
          _sortUrgentByProximity(prefetched, userLatitude, userLongitude);
          _urgentPosts = prefetched;
          _urgentLoadedAt = DateTime.now();
          return;
        }
      }

      final results = await Connectivity().checkConnectivity();
      final offline = results.isEmpty || results.every((r) => r == ConnectivityResult.none);
      if (offline) {
        // Offline is not emptiness. This used to assign `const []`, which blanked
        // the Urgent screen and zeroed the Discover badge the instant signal
        // dropped — discarding data that was on screen a second earlier. The
        // last known requests stay; each card's own expiry filter removes any
        // whose window closes meanwhile, so nothing stale is ever actionable.
        return;
      }

      final fetched = await PostService.fetchUrgentPosts(limit: limit);
      if (seq != _urgentRequestSeq) return;
      _sortUrgentByProximity(fetched, userLatitude, userLongitude);
      _urgentPosts = fetched;
      _urgentLoadedAt = DateTime.now();
    } catch (e) {
      if (seq != _urgentRequestSeq) return;
      _errors.set(AppFeature.urgent, ErrorMapper.toMessage(e, context: ErrorContext.loadFeed));
      debugPrint('[AppProvider] loadUrgentPosts failed: $e');
    } finally {
      if (seq == _urgentRequestSeq) {
        _warmPostMedia(_urgentPosts);
        _isLoadingUrgentPosts = false;
        notifyListeners();
      }
    }
  }

  /// Urgent prioritization: nearest first (when both sides have coordinates),
  /// newest as tie-break and fallback. Extracted so the prefetch-consumption
  /// path applies the exact same ordering as a live fetch.
  void _sortUrgentByProximity(
    List<PostModel> posts,
    double? userLatitude,
    double? userLongitude,
  ) {
    posts.sort((a, b) {
      final aHasCoords = a.latitude != null && a.longitude != null && userLatitude != null && userLongitude != null;
      final bHasCoords = b.latitude != null && b.longitude != null && userLatitude != null && userLongitude != null;
      if (aHasCoords && bHasCoords) {
        final ad = distanceKm(userLatitude!, userLongitude!, a.latitude!, a.longitude!);
        final bd = distanceKm(userLatitude!, userLongitude!, b.latitude!, b.longitude!);
        final byDistance = ad.compareTo(bd);
        if (byDistance != 0) return byDistance;
        return b.createdAt.compareTo(a.createdAt);
      }
      if (aHasCoords != bHasCoords) return aHasCoords ? -1 : 1;
      return b.createdAt.compareTo(a.createdAt);
    });
  }

  /// Create a new post. Requires [currentUserId] (real user id from auth).
  Future<PostModel?> createPost(
    PostModel post, {
    required String? currentUserId,
    List<XFile>? imageFiles,
    void Function(int completed, int total)? onImageUploadProgress,
  }) async {
    _isPosting = true;
    _errors.clear(AppFeature.posting);
    notifyListeners();

    try {
      await AuthService.ensureCurrentUserInSupabase();
      final createdPost = await PostService.createPost(
        post,
        currentUserId: currentUserId,
        imageFiles: imageFiles,
        onImageUploadProgress: onImageUploadProgress,
      );

      // PostService returns a FEED-SHAPED post (author id, name, avatar,
      // reputation warmed, server timestamp), so this optimistic insert puts a
      // complete card at the top of Discover — correct owner badge, correct
      // CTA, no '?', no placeholder. Nothing further is fetched.
      //
      // Replace-if-present rather than blind insert: a concurrent loadPosts can
      // land the same row first, and two cards for one post is its own bug.
      //
      // Spliced, not installed: the card appears at the top of the feed the
      // author is looking at, in place, with no crossfade and no scroll reset —
      // and `_installed` learns about it too, so the rebuild that follows knows
      // this post is theirs and already accounted for.
      _splice((posts) {
        final existing = posts.indexWhere((p) => p.id == createdPost.id);
        if (existing != -1) {
          posts[existing] = createdPost;
        } else {
          posts.insert(0, createdPost);
        }
      });
      _recordCreated(createdPost);
      _warmPostMedia([createdPost]);
      _cachePostsIfDefault();
      // Emergency posts must surface in the Urgent section immediately —
      // forced, because the whole point is that the thing that just happened
      // is now in the list.
      if (createdPost.isUrgent || createdPost.urgency == Urgency.urgent) {
        unawaited(loadUrgentPosts(force: true));
      }
      // The corpus changed, so the ranking is due — but quietly. The card above
      // is where the author expects to find what they just published, and a
      // rebuild would demote it (own posts score −25). Offered, not applied.
      unawaited(loadPosts(reason: FeedInvalidation.authored));
      notifyListeners();
      return createdPost;
    } catch (e) {
      _errors.set(
        AppFeature.posting,
        ErrorMapper.toMessage(e, context: post.type.newPostErrorContext),
      );
      debugPrint('[AppProvider] createPost failed: $e');
      return null;
    } finally {
      _isPosting = false;
      notifyListeners();
    }
  }

  /// Create a new job. Requires [currentUserId].
  Future<JobModel?> createJob(
    JobModel job, {
    required String? currentUserId,
    List<XFile>? imageFiles,
    void Function(int completed, int total)? onImageUploadProgress,
  }) async {
    _isPosting = true;
    _errors.clear(AppFeature.posting);
    notifyListeners();

    try {
      await AuthService.ensureCurrentUserInSupabase();
      final createdJob = await PostService.createJob(
        job,
        currentUserId: currentUserId,
        imageFiles: imageFiles,
        onImageUploadProgress: onImageUploadProgress,
      );

      // A created job reaches the feed through the next load, like every
      // other listing: the parallel `_jobs` list it used to be spliced into
      // was read by exactly one screen, and that screen is gone. My Posts is
      // the author's own list, though, and must not wait for a load.
      _recordCreated(createdJob.toPostModel());
      _warmAvatarUrls([createdJob.authorAvatarUrl]);
      notifyListeners();
      return createdJob;
    } catch (e) {
      _errors.set(
        AppFeature.posting,
        ErrorMapper.toMessage(e, context: ErrorContext.createJob),
      );
      debugPrint('[AppProvider] createJob failed: $e');
      return null;
    } finally {
      _isPosting = false;
      notifyListeners();
    }
  }

  /// Add post to local list (for optimistic updates)
  void addPost(PostModel post) {
    _splice((posts) => posts.insert(0, post));
    notifyListeners();
  }


  /// Delete (archive) a listing. Only the author may.
  ///
  /// [authorUserId] is the listing's author as the CALLER already knows it —
  /// every delete starts from a listing that is on screen, so the caller is
  /// holding the row. It used to be looked up in the in-memory feeds instead,
  /// which made the check depend on whether the listing happened to be in a
  /// cached list: a job opened from My Posts is not in `_posts`, so the lookup
  /// fell through to the parallel `_jobs` corpus, and the delete worked only
  /// because that corpus was loaded on every launch. With the corpus gone the
  /// lookup would have failed silently and the button would have done nothing.
  ///
  /// This is a UX guard, not the enforcement: `JobsService.archivePost` is
  /// policy-enforced server-side and is what actually decides.
  Future<bool> deletePost(
    String postId,
    String? currentUserId, {
    String? authorUserId,
  }) async {
    // Every failing exit below writes the slot, and it starts clear: the
    // caller shows `postingError` as the reason, and it used to replay an
    // older failure from an unrelated action when an early return wrote none.
    _errors.clear(AppFeature.posting);
    if (currentUserId == null || currentUserId.isEmpty) {
      _errors.set(AppFeature.posting, 'Sign in to remove this post.');
      return false;
    }
    var authorId = authorUserId;
    if (authorId == null || authorId.isEmpty) {
      final match = _posts.where((p) => p.id == postId);
      authorId = match.isEmpty ? null : match.first.authorUserId;
    }
    if (authorId == null || authorId != currentUserId) {
      _errors.set(AppFeature.posting, 'Only the person who posted this can remove it.');
      return false;
    }
    try {
      // Soft delete / archive via the backend (policy-enforced; never hard-deletes,
      // so reviews, reputation, escrow, disputes and chat history are preserved).
      await JobsService.archivePost(postId: postId, userId: currentUserId);
      _archivedPostIds = {..._archivedPostIds, postId};
      _splice((posts) => posts.removeWhere((p) => p.id == postId));
      _cachePostsIfDefault();
      notifyListeners();
      return true;
    } catch (e) {
      // Mapped, not forwarded. The policy refusals ("Funds are currently held.
      // Resolve or complete the job before removing it.") are the backend's
      // own sentences and still read as written; what used to be forwarded
      // with them was everything else in JobsException.message — a 404 naming
      // the post's id, and the raw Node text the backend's catch-all filter
      // puts in a 500 ("Cannot read properties of null (reading '…')").
      _errors.set(
        AppFeature.posting,
        ErrorMapper.toMessage(e, context: ErrorContext.delete),
      );
      debugPrint('[ARCHIVE] failed: $e');
      return false;
    }
  }

  // NOTE: A direct "mark job completed" path was removed here (Sprint 1, Phase 1.2).
  // It wrote posts.status='completed' straight to the DB, bypassing escrow, payout
  // and notifications, which could desync job state from payment state. Completion
  // now flows exclusively through the backend escrow lifecycle:
  //   provider → POST /jobs/mark-complete  →  client → POST /jobs/approve.

  // ==================== APPLICATIONS ====================

  /// Load the set of posts the user has already applied to, so every card can
  /// show a stable "Applied / Offer sent" state that survives refresh. One
  /// query for all of them; safe to call repeatedly (idempotent). Clears on
  /// logout (empty [userId]).
  ///
  /// The disk copy is read first, so after the first launch the answer is
  /// there before any post can be opened (post detail holds its action bar
  /// empty until [appliedStateKnown], rather than showing "Offer Service" and
  /// flipping). The server's answer then replaces it.
  Future<void> loadMyApplications(String? userId) async {
    if (userId == null || userId.isEmpty) {
      _appliedUid = '';
      _appliedKnownFor = '';
      _appliedLoadGen++;
      if (_appliedPostIds.isNotEmpty) {
        _appliedPostIds = {};
        notifyListeners();
      }
      return;
    }
    final gen = ++_appliedLoadGen;
    _appliedUid = userId;
    _appliedDuringLoad.clear();
    if (_appliedKnownFor != userId) {
      final stored = await _readAppliedFromDisk(userId);
      if (gen != _appliedLoadGen) return;
      if (stored != null) {
        _appliedPostIds = {...stored, ..._appliedDuringLoad};
        _appliedKnownFor = userId;
        notifyListeners();
      }
    }
    try {
      final apps = await ApplicationService.getMyApplications(userId);
      // Signed out, or another load started, while this one was in flight.
      if (gen != _appliedLoadGen) return;
      // An apply that landed while the query was in flight may not be in its
      // answer; keep it rather than flip that post back to "Offer Service".
      _appliedPostIds = {
        ...apps.map((a) => a.postId).where((id) => id.isNotEmpty),
        ..._appliedDuringLoad,
      };
      _appliedKnownFor = userId;
      notifyListeners();
      unawaited(_writeAppliedToDisk(userId, _appliedPostIds));
    } catch (e) {
      // Non-fatal: an unavailable applications query just leaves the last known
      // set in place (better than dropping every "Applied" badge on a blip).
      // A failure is never published as "applied to nothing": the query
      // throws, it does not return [].
      debugPrint('[AppProvider] loadMyApplications failed: $e');
    }
  }

  /// Whether [hasAppliedTo] can be trusted for [userId] yet: true once the
  /// applied set has come from disk or the server for this account.
  bool appliedStateKnown(String userId) =>
      userId.isNotEmpty && _appliedKnownFor == userId;

  static String _appliedPrefsKey(String userId) =>
      'help24_applied_posts_$userId';

  /// Null when nothing is stored for [userId] (or it cannot be read), which
  /// is different from an empty set: "applied to nothing" is a real answer.
  static Future<Set<String>?> _readAppliedFromDisk(String userId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList(_appliedPrefsKey(userId))?.toSet();
    } catch (e) {
      debugPrint('[AppProvider] applied set read failed: $e');
      return null;
    }
  }

  static Future<void> _writeAppliedToDisk(
      String userId, Set<String> ids) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_appliedPrefsKey(userId), ids.toList());
    } catch (e) {
      debugPrint('[AppProvider] applied set write failed: $e');
    }
  }

  /// Record that the current user has just responded to [postId], so every
  /// card showing it flips to its done state without waiting for the next
  /// [loadMyApplications].
  ///
  /// Called by the ONE apply flow (`post_flows.applyToListing`). It replaced a
  /// pair of near-identical `submitApplicationToX` methods that each re-did the
  /// submission and its bookkeeping — the Jobs tab used one, nothing used the
  /// other, and the shared flow used neither.
  void markApplied(String postId) {
    if (postId.isEmpty) return;
    _appliedDuringLoad.add(postId);
    if (_appliedPostIds.contains(postId)) return;
    _appliedPostIds = {..._appliedPostIds, postId};
    notifyListeners();
    // Only once the set is complete: writing a partial set would make the
    // disk claim "applied to these and nothing else" on the next launch.
    if (_appliedUid.isNotEmpty && _appliedKnownFor == _appliedUid) {
      unawaited(_writeAppliedToDisk(_appliedUid, _appliedPostIds));
    }
  }

  // submitApplicationToPost / submitApplicationToJob removed. They were two
  // copies of one submission — the Jobs tab called the second, nothing called
  // the first, and the shared apply flow called neither, which is how the job
  // path came to have an ownership story of its own. Submission now happens in
  // exactly one place (ApplicationService.submitApplication, reached only via
  // post_flows.applyToListing) and the applied state is recorded by
  // [markApplied] above.

  /// Legacy method for backward compatibility
  void addApplicationToPost(String postId, Application application) {
    if (!_posts.any((p) => p.id == postId)) return;
    _splice((posts) {
      final index = posts.indexWhere((p) => p.id == postId);
      final post = posts[index];
      posts[index] =
          post.copyWith(applications: [...post.applications, application]);
    });
    notifyListeners();
  }


  // ==================== CONVERSATIONS ====================

  /// Account that OWNS the conversations currently in [_conversations].
  ///
  /// Only ever changes when the signed-in account changes. It used to double as
  /// "is the stream running", and the offline path reset it to '' so a retry
  /// could get through — which meant the next call read "different account",
  /// wiped the list it had just hydrated from disk, and re-read it across an
  /// await. Any unrelated notifyListeners() landing in that window painted an
  /// empty Messages tab. The two questions are now two fields.
  String _conversationsUserId = '';

  /// Account the store subscription and [ChatSync] run for ('' = none).
  String _conversationsSubscribedUserId = '';

  StreamSubscription<ChatChange>? _chatStoreSubscription;
  Timer? _conversationReload;

  /// THE MESSAGES TAB IS A VIEW OF THE CHAT DATABASE.
  ///
  /// It used to be the last emission of a network stream, hydrated from a
  /// SharedPreferences snapshot of the emission before. Whatever that stream
  /// published — including a list in which every name had become "?" because
  /// one lookup failed — was shown and saved. Now:
  ///
  /// 1. The list is read from [ChatStore] FIRST: no auth refresh, socket or
  ///    request stands in front of it, so a cold start on a plane paints the
  ///    whole list, names and photos included.
  /// 2. It is re-read whenever the store changes ([ChatStore.changes]) —
  ///    a sync, a push written by the background isolate, a chat opened.
  /// 3. [ChatSync] is started; it is the only writer from the network.
  ///
  /// Idempotent per account, and survives tab switches.
  Future<void> loadConversations(String currentUserId) async {
    if (currentUserId.isEmpty) {
      resetForSignOut();
      return;
    }
    if (_conversationsSubscribedUserId == currentUserId) return;
    // Switching users: drop the outgoing account's list BEFORE anything can
    // paint. Previously this was left in place and merged against, so the new
    // account inherited whatever the old one had.
    if (_conversationsUserId != currentUserId) {
      _conversations = [];
    }
    _conversationsUserId = currentUserId;
    _conversationsSubscribedUserId = currentUserId;
    // Hand the outbox its owner. It reads what a previous session left queued
    // on disk and drains it on every reconnect edge from here on — which is
    // what makes a message composed offline arrive without the user having to
    // re-open that exact conversation. Idempotent per uid; does not block.
    unawaited(OutboxStore.instance.start(currentUserId));
    _errors.clear(AppFeature.messages);

    _chatStoreSubscription?.cancel();
    _chatStoreSubscription = ChatStore.instance.changes.listen((change) {
      if (change.owner.isNotEmpty && change.owner != currentUserId) return;
      if (!change.touchesList) return;
      // Coalesce a burst of writes (a sync, then its avatars) into one read.
      _conversationReload?.cancel();
      _conversationReload = Timer(const Duration(milliseconds: 30), () {
        unawaited(_reloadConversations(currentUserId, fromWrite: true));
      });
    });
    ChatSync.instance.firstLoadError
      ..removeListener(_onFirstChatLoadError)
      ..addListener(_onFirstChatLoadError);

    // The skeleton is for a true first run only: nothing stored, and a network
    // that might answer. Offline with nothing stored is a different screen.
    _isLoadingConversations = _conversations.isEmpty;
    await ChatStore.instance.open(currentUserId);
    if (_conversationsUserId != currentUserId) return;
    await _reloadConversations(currentUserId);
    if (_conversationsUserId != currentUserId) return;
    if (_conversations.isNotEmpty || NetworkHealth.isOffline) {
      _isLoadingConversations = false;
    }
    notifyListeners();
    ChatSync.instance.start(currentUserId);
  }

  Future<void> _reloadConversations(String uid, {bool fromWrite = false}) async {
    final list = await ChatStore.instance.loadConversations(uid);
    if (_conversationsUserId != uid) return;
    _conversations = list;
    // A write is a sync (or a push) having answered: whatever it said,
    // including "no conversations", is no longer loading.
    if (fromWrite || list.isNotEmpty) _isLoadingConversations = false;
    if (list.isNotEmpty) _errors.clear(AppFeature.messages);
    _warmAvatarCache(list);
    notifyListeners();
  }

  /// The first load failed with nothing stored — the one failure the Messages
  /// tab should say out loud ("couldn't load", with a retry).
  void _onFirstChatLoadError() {
    final error = ChatSync.instance.firstLoadError.value;
    if (error == null) {
      if (_errors[AppFeature.messages] != null) {
        _errors.clear(AppFeature.messages);
        notifyListeners();
      }
      return;
    }
    if (_conversations.isNotEmpty) return;
    _errors.set(AppFeature.messages,
        ErrorMapper.toMessage(error, context: ErrorContext.loadContent));
    _isLoadingConversations = false;
    notifyListeners();
  }

  /// Pull-to-refresh: ask the server now. The list is never cleared, so
  /// nothing blinks — the store change repaints it.
  Future<void> refreshConversations(String currentUserId) async {
    if (currentUserId.isEmpty) return;
    if (_conversationsSubscribedUserId != currentUserId) {
      await loadConversations(currentUserId);
      return;
    }
    await ChatSync.instance.syncNow();
  }

  void stopListeningToConversations() {
    _chatStoreSubscription?.cancel();
    _chatStoreSubscription = null;
    _conversationReload?.cancel();
    ChatSync.instance.stop();
    // Stops the SYNC, not the ownership: the list stays readable and stays
    // attributed to the account it belongs to.
    _conversationsSubscribedUserId = '';
  }

  /// Whether this provider has been torn down.
  ///
  /// Nearly every load here is fire-and-forget and finishes in a `finally` that
  /// notifies — so a teardown that lands mid-flight (a hot restart, a widget
  /// test, a sign-out racing the launch loads) leaves a request that will call
  /// `notifyListeners()` on a disposed object and throw. The work itself is
  /// already harmless by then; only the notification is illegal.
  bool _disposed = false;

  /// Silent after disposal instead of fatal. Overridden rather than guarded at
  /// the ~30 call sites, because a rule that has to be remembered thirty times
  /// is a rule that will be forgotten once.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    SessionScope.instance.unregister(this);
    _chatStoreSubscription?.cancel();
    _conversationReload?.cancel();
    ChatSync.instance.firstLoadError.removeListener(_onFirstChatLoadError);
    _searchDebounce?.cancel();
    _viewerGraceTimer?.cancel();
    super.dispose();
  }

  /// URLs already fed to the image cache this session (avoid re-resolving).
  final Set<String> _warmedAvatarUrls = {};

  /// Kick off image downloads into cached_network_image's cache the moment
  /// data mentioning them lands (feed, jobs, conversations) — the image is
  /// then already decoded when its card/tile builds, so it is never seen
  /// loading. Fire-and-forget; errors are swallowed by the pipeline.
  void _warmImageUrls(Iterable<String> urls, {int cap = 40}) {
    var started = 0;
    for (final url in urls) {
      if (started >= cap) break;
      if (url.isEmpty || !_warmedAvatarUrls.add(url)) continue;
      started++;
      try {
        // The shared small-avatar entry (utils/avatar_images.dart), not the
        // full photo: it is the exact image every card, the job screen and
        // chat paint, so the face is there the moment a post opens. (Warming
        // the full size downloaded the file but left the screen to decode a
        // second, smaller copy, which showed as initials then the photo.)
        smallAvatarProvider(url).resolve(ImageConfiguration.empty);
      } catch (_) {
        // Never let a bad URL disturb the provider.
      }
    }
  }

  void _warmAvatarUrls(Iterable<String> urls, {int cap = 40}) =>
      _warmImageUrls(urls, cap: cap);

  /// Warm the AVATAR and the COVER IMAGE of each post together.
  ///
  /// Only avatars were warmed before, which is precisely why Discover came up
  /// in two waves — text and faces first, then the photos a moment later. A
  /// post card's photo is the largest thing on it and the last thing to arrive;
  /// warming it from the same data that produced the card is what lets the two
  /// land in the same frame.
  ///
  /// Only the FIRST image of each post: it is the only one a card shows, and
  /// pulling the whole gallery down would spend a launch's bandwidth on photos
  /// nobody has asked to see.
  void _warmPostMedia(Iterable<PostModel> posts, {int cap = 30}) {
    final list = posts.take(cap).toList();
    _warmImageUrls(list.map((p) => p.authorAvatar), cap: cap);
    // Covers as the card shows them: the upload-time thumbnail (or the photo
    // when a post has none) at the card's decode size (utils/feed_images.dart).
    for (final p in list) {
      if (p.images.isEmpty || p.images.first.isEmpty) continue;
      if (!_warmedAvatarUrls.add('card:${p.images.first}')) continue;
      unawaited(warmFeedCardImage(p.images.first));
    }
    // And the full-size cover on disk, behind the thumbnails, so opening a
    // post shows its photo at once (utils/post_photos.dart). A few on mobile
    // data, more on Wi-Fi.
    unawaited(prefetchPostPhotos(
        list.where((p) => p.images.isNotEmpty).map((p) => p.images.first)));
  }

  /// The cover images of the first [count] posts, in order — the screenful the
  /// user actually opens onto. Used by [_precacheFirstScreen].
  static List<String> _coverUrls(Iterable<PostModel> posts, int count) => posts
      .take(count)
      .map((p) => p.images.isEmpty ? '' : p.images.first)
      .where((u) => u.isNotEmpty)
      .toList();

  /// Hold the LAUNCH until the first screenful's photos are decoded — but only
  /// for whatever is left of the splash's own deadline, and never a millisecond
  /// past it.
  ///
  /// The splash is already being held for the ranking; these downloads run in
  /// that same window rather than after it. What this removes is the very
  /// specific thing reported: Discover appearing complete and its photos
  /// filling in a second later. It cannot make the launch slower than it
  /// already was — when the budget is gone, this returns immediately and the
  /// images finish behind a screen that is already up, exactly as before.
  Future<void> _precacheFirstScreen(List<PostModel> posts) async {
    // ONLY while the splash is actually covering the screen. Once it has handed
    // over — or in a test, where no launch is running at all — there is nothing
    // hiding the wait, and holding a paint behind image downloads would be the
    // opposite of the fix: a delay the user can see, to avoid one they can't.
    if (!LaunchSequence.isHoldingSplash) return;

    final urls = _coverUrls(posts, 4);
    if (urls.isEmpty) return;

    // Leave the last slice of the deadline to the handover itself.
    final elapsed = LaunchSequence.sinceStart;
    if (elapsed < 0) return;
    final budget = LaunchSequence.deadline - Duration(milliseconds: elapsed + 250);
    if (budget <= Duration.zero) return;

    final started = DateTime.now();
    await Future.wait(
      urls.map(warmFeedCardImage),
    ).timeout(budget, onTimeout: () => const []);
    debugPrint('[LAUNCH] first-screen images settled in '
        '${DateTime.now().difference(started).inMilliseconds}ms '
        '(budget ${budget.inMilliseconds}ms, ${urls.length} images)');
  }

  /// Rows whose photo is already a file on this phone (ChatMediaStore) need
  /// nothing from the image cache; the rest are warmed so they do not pop in.
  void _warmAvatarCache(List<Conversation> list) => _warmAvatarUrls(list
      .take(30)
      .where((c) => c.userAvatarPath == null)
      .map((c) => c.userAvatar));

  /// Sum of unread messages across all conversations.
  int get totalUnreadCount =>
      _conversations.fold(0, (sum, c) => sum + c.unreadCount);

  /// Repaint conversation consumers after device-local state changed
  /// (e.g. clear-conversation watermark, mute toggles) — the data the tiles
  /// read lives in ChatLocalPrefs, not in this provider.
  void touchConversations() => notifyListeners();

  /// Instantly zero the local unread badge for a chat the user just opened.
  /// The DB reset happens in ChatServiceSupabase.markMessagesSeen().
  void markConversationRead(String chatId) {
    final idx = _conversations.indexWhere((c) => c.id == chatId);
    if (idx == -1 || _conversations[idx].unreadCount == 0) return;
    _conversations[idx] = _conversations[idx].copyWith(unreadCount: 0);
    notifyListeners();
    // Kept at zero across a restart, not just for this session.
    unawaited(ChatStore.instance.markRead(_conversationsUserId, chatId));
  }

  // ── Active chat tracking (for notification suppression) ──────────────────
  String? _activeChatId;
  String? get activeChatId => _activeChatId;

  /// Called by ChatScreen on open/close so foreground FCM for the current
  /// chat is suppressed (the user already sees the messages).
  ///
  /// The outbox needs the same fact for a different reason: ChatScreen sends
  /// for the thread it is showing, so the store's reconnect drain must skip it
  /// or one queued message gets two senders. Routed through here rather than
  /// added as a second call in ChatScreen — "which chat is on screen" should
  /// have one answer, not two that can drift.
  void setActiveChatId(String? chatId) {
    _activeChatId = chatId;
    OutboxStore.instance.setActiveChat(chatId ?? '');
    // No notifyListeners() — this is only read by the FCM handler.
  }

  // ensureConversationOnApply removed. It had NO callers — chats are created on
  // first send, by ChatScreen, through ChatServiceSupabase.createChat (see the
  // pending-Conversation pattern in post_flows). Its only live effect was to
  // write the shared error slot from a Messages-shaped failure, which the
  // Discover feed could then render as its own. Dead code that could only cause
  // contamination.

  /// Update a conversation in the local list
  ///
  /// A chat created on first send appears at once; one already in the list is
  /// left as the database has it (see [ChatStore.upsertConversation] — a row
  /// built on the send path must not roll back a newer preview or count). The
  /// store write then repaints the list from the database.
  void updateConversation(Conversation conversation) {
    final index = _conversations.indexWhere((c) => c.id == conversation.id);
    if (index == -1) {
      _conversations.insert(0, conversation);
      notifyListeners();
    }
    if (_conversationsUserId.isNotEmpty) {
      unawaited(ChatStore.instance.upsertConversation(_conversationsUserId, conversation));
    }
  }

  // ==================== THEME ====================

  /// SharedPreferences key holding a [ThemePreference.storageKey].
  static const String themePrefsKey = 'themeMode';

  /// Legacy boolean key (pre-Theme milestone). Read once at startup and
  /// migrated to [themePrefsKey]; never written again.
  static const String legacyThemePrefsKey = 'isDarkMode';

  void setThemePreference(ThemePreference preference) {
    if (_themePreference == preference) return;
    _themePreference = preference;
    notifyListeners();
    // Persist immediately; fire-and-forget (non-blocking).
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setString(themePrefsKey, preference.storageKey),
    );
  }

  /// Resolve the startup theme, migrating the legacy boolean exactly once.
  ///
  /// Migration rule — chosen so NO existing user is flipped:
  ///   * `themeMode` present  → the user has already used the new picker.
  ///   * `isDarkMode` present → they explicitly toggled the old switch, so
  ///     that choice is preserved as an EXPLICIT Light/Dark (not "system",
  ///     which could visibly change their app on first launch).
  ///   * neither present      → Device Default, the new default.
  static Future<ThemePreference> loadThemePreference(SharedPreferences prefs) async {
    final stored = prefs.getString(themePrefsKey);
    if (stored != null) return ThemePreference.fromStorage(stored);

    if (prefs.containsKey(legacyThemePrefsKey)) {
      final wasDark = prefs.getBool(legacyThemePrefsKey) ?? true;
      final migrated = wasDark ? ThemePreference.dark : ThemePreference.light;
      await prefs.setString(themePrefsKey, migrated.storageKey);
      return migrated;
    }
    return ThemePreference.system;
  }

  // ==================== FILTERS ====================

  /// Update the search box.
  ///
  /// Debounced: this used to fire a FULL feed query — 50 rows with joined
  /// users, images and every applicant — on every single keystroke, unthrottled
  /// and unsequenced (audit §3.7). Typing "electrician" cost eleven of them.
  /// The text still updates instantly (the client-side filter in
  /// [filteredPosts] keeps the list responsive); only the network call waits.
  ///
  /// Set [submitted] when the user actually commits the search — that, and
  /// only that, is recorded as a behavioural signal. Prefixes like "electr"
  /// are not things anyone searched for, and storing them would fill the
  /// affinity table with fragments.
  void setSearchQuery(String query, {bool submitted = false}) {
    _searchQuery = query;
    notifyListeners();

    _searchDebounce?.cancel();
    if (submitted) {
      InteractionTracker.instance.trackSearch(query);
      loadPosts(reason: FeedInvalidation.query);
      return;
    }
    _searchDebounce =
        Timer(_searchDebounceDelay, () => loadPosts(reason: FeedInvalidation.query));
  }

  /// Switch tabs — and show that tab's posts in the same frame.
  ///
  /// WHY THIS IS NOT JUST A RELOAD
  /// -----------------------------
  /// Tapping Requests used to mean: change the question, discover that nothing
  /// on screen answers it, fall through to skeletons, and wait for a round trip.
  /// The ranking for that tab was usually seconds old and perfectly good — the
  /// app had simply thrown it away when the user left. Shimmer on a healthy
  /// connection is a rendering of that decision, not of the network.
  ///
  /// Three ways to fill the tab, in order of how good the answer is:
  ///   1. the ranking we already have for exactly this question — install it,
  ///      and rebuild in the background only once it is past its TTL;
  ///   2. the visible page, re-scoped — a placeholder, replaced by the real
  ///      scoped page the moment it lands;
  ///   3. nothing to show: skeletons, as before.
  void setSelectedFilter(String filter) {
    if (_selectedFilter != filter) _dropPendingFeed();
    _selectedFilter = filter;
    // An explicit reload supersedes a pending debounced one. Switching tabs
    // clears the search box first, so without this the tab's own load would be
    // followed 350 ms later by an identical duplicate.
    _searchDebounce?.cancel();

    final scope = _scopeForFilter;
    final identity = _identityFor(scope, _currentFilters);
    if (_installRemembered(identity)) return;

    final seed = _seedFor(scope, identity);
    if (seed != null) _install(seed);
    notifyListeners();
    loadPosts(reason: FeedInvalidation.query);
  }

  /// Make sure this viewer's filter history is in memory.
  ///
  /// Load-on-demand rather than load-on-sign-in, because there is no sign-in to
  /// hang it off for most of the audience: Discover is fully browsable signed
  /// out, and the auth listener that announces a viewer only fires when the uid
  /// CHANGES — so a signed-out cold start never announced one at all, and the
  /// Recent row never appeared for exactly the sessions that browse the most.
  ///
  /// Idempotent and cheap after the first call, so both readers (the sheet
  /// opening, and the apply that records) can simply ask.
  Future<void> ensureFilterHistoryLoaded() =>
      FilterHistoryService.instance.load(_viewerUserId ?? '');

  /// Put [selection] in force, and issue AT MOST ONE feed request.
  ///
  /// This replaces six individual setters that the filter sheet called in
  /// sequence. The first of them was `clearFilters()`, which issued a full
  /// ranked request with the filters already emptied and the new ones not yet
  /// applied; the screen then issued a second one when the sheet closed. Every
  /// apply cost two round trips, the first of which existed only to be thrown
  /// away by the request-sequence guard.
  ///
  /// Returns whether anything actually changed, so a caller can tell an apply
  /// from a no-op without comparing state itself. Cancelling the sheet does not
  /// call this at all.
  Future<bool> applyFilterSelection(FilterSelection selection) async {
    final before = filterSelection;
    if (before == selection) {
      // Nothing changed — the user opened the sheet and pressed Search without
      // touching it, or restored the filter that was already in force. Silence
      // is the correct response; a reload here would re-rank a feed somebody is
      // reading in exchange for the same posts.
      debugPrint('[FILTER] unchanged - no request');
      return false;
    }

    // Choosing a category is one of the clearest statements of intent the app
    // receives — ranking signal 9 reads it back as category affinity. Only
    // NEWLY added ones are tracked: re-applying a filter you already had is not
    // a fresh statement of interest.
    for (final category in selection.categories) {
      if (!before.categories.contains(category)) {
        InteractionTracker.instance.trackCategoryOpen(category);
      }
    }

    _selectedCategories = Set<String>.from(selection.categories);
    _selectedCity = selection.city;
    _selectedArea = selection.area;
    _priceRange = RangeValues(selection.minPrice, selection.maxPrice);
    _selectedUrgency = selection.urgency;

    // Remembered on APPLY, which is the only moment we know a filter set was
    // something the user actually wanted. Fire-and-forget: a disk failure must
    // never delay the feed request the user is waiting on. Loaded first, so the
    // new entry is prepended to what is already stored rather than replacing it.
    unawaited(ensureFilterHistoryLoaded()
        .then((_) => FilterHistoryService.instance.record(selection)));

    notifyListeners();
    _searchDebounce?.cancel();

    // The question may already be answered. A filter set the user has applied
    // before in this session — every tap on the Recent row, and every Clear All
    // back to the default page — is a question `_snapshotsByQuery` is still
    // holding the ranking for. Measured: 1.8 s on the wire versus one frame.
    //
    // Deliberately AFTER the state assignment above, so `_currentFilters`
    // describes the new selection and the identity we look up is the one the
    // user just asked for.
    if (_installRemembered(_identityFor(_scopeForFilter, _currentFilters))) {
      return true;
    }

    await loadPosts(reason: FeedInvalidation.query);
    return true;
  }

  /// Drop every filter. Reloads only if something was actually in force.
  Future<bool> clearFilters() => applyFilterSelection(FilterSelection.none);

  /// Tell the recommendation engine who is looking and from where.
  ///
  /// This replaces `setPriorityLocationCity`, which stored a city name that
  /// nothing ever read. Ranking uses real coordinates: distance is measured,
  /// not inferred from whether two location strings happen to share a word.
  ///
  /// Reloads the feed only when something material actually changed.
  ///
  /// "Material" used to mean `latitude != _viewerLatitude` — a raw double
  /// comparison, on a value the GPS revises by a few metres every time anything
  /// asks for it. Every one of those revisions cost a full Discover reload AND
  /// a full Jobs reload, and each reload re-sorted the cards on screen. Standing
  /// still was enough to make the feed churn.
  ///
  /// Significance is now a real distance ([FeedIdentity.significantMoveKm]), and
  /// an account change is handled differently from a move: signing in replaces
  /// the feed (it belongs to someone else now), while walking a kilometre offers
  /// a rebuild rather than performing one.
  void setViewer({String? userId, double? latitude, double? longitude}) {
    final nextUserId = (userId?.trim().isEmpty ?? true) ? null : userId!.trim();
    final firstResolution = !_viewerResolved;

    final before = FeedIdentity(
      userId: _viewerUserId,
      latitude: _viewerLatitude,
      longitude: _viewerLongitude,
      profileRevision: _profileRevision,
    );
    final after = FeedIdentity(
      userId: nextUserId,
      latitude: latitude,
      longitude: longitude,
      profileRevision: _profileRevision,
    );
    final reason = before.invalidationFrom(after);

    _viewerUserId = nextUserId;
    _viewerLatitude = latitude;
    _viewerLongitude = longitude;
    InteractionTracker.instance.setUser(nextUserId);
    // Filter history belongs to the person, so it is (re)read whenever we learn
    // who that is. Idempotent per account; a different uid reads a different key
    // and therefore cannot surface the previous account's searches.
    unawaited(ensureFilterHistoryLoaded());

    // The identity has now been heard from, whoever it turned out to be. This
    // releases the first ranking, which deliberately waited so it could be
    // computed for the right person the first time.
    if (firstResolution) {
      _viewerResolved = true;
      _viewerGraceTimer?.cancel();
      _viewerGraceTimer = null;
      notifyListeners();
      // The launch ranking already went out for exactly this person, from
      // exactly this position, before the first frame — its answer is on its
      // way. Asking again would fetch the same page and then install it over
      // the one that arrives first, which is a reshuffle produced by nothing
      // but duplicate work.
      if (StartupPrefetch.answers(
        userId: nextUserId,
        latitude: latitude,
        longitude: longitude,
      )) {
        debugPrint('[FEED] viewer resolved - launch ranking already answers it');
        return;
      }
      unawaited(loadPosts(reason: FeedInvalidation.explicit));
      return;
    }

    if (reason.isNone) return;
    notifyListeners();
    // A sign-in/sign-out replaces the feed; a move offers one. loadPosts reads
    // the reason and decides — see _shouldInstall.
    unawaited(loadPosts(reason: reason));
  }

  /// Re-run the current filters. NOT the apply path — see
  /// [applyFilterSelection], which is what the filter sheet returns into.
  /// This exists for callers that genuinely want to re-ask the same question.
  Future<void> applyFilters() async {
    _searchDebounce?.cancel();
    await loadPosts(reason: FeedInvalidation.query);
  }

  bool get hasActiveFilters => filterSelection.isNotEmpty;

  /// Case-folded view of the selected categories, rebuilt only when the
  /// selection changes — `filteredPosts` runs per post on every rebuild.
  Set<String> _selectedCategoriesFoldedCache = const {};
  Set<String> _selectedCategoriesFoldedFor = const {};

  Set<String> get _selectedCategoriesFolded {
    if (!identical(_selectedCategoriesFoldedFor, _selectedCategories)) {
      _selectedCategoriesFoldedFor = _selectedCategories;
      _selectedCategoriesFoldedCache =
          _selectedCategories.map((c) => c.toLowerCase()).toSet();
    }
    return _selectedCategoriesFoldedCache;
  }

  /// [filteredPosts]' last answer, and the inputs it was computed from.
  ///
  /// The getter is read several times per frame (presentation state, the result
  /// count, the list itself) and now runs over every post the reader has paged
  /// through — thousands, not twenty. Every input is replaced rather than
  /// mutated (`_posts` by [_install], [_splice] and [loadMorePosts]; the
  /// category set by its setters), so identity is a sound cache key.
  List<PostModel>? _filteredMemo;
  _FilterInputs? _filteredMemoKey;

  /// Get filtered posts (local filtering for instant UI)
  List<PostModel> get filteredPosts {
    final key = _FilterInputs(
      posts: _posts,
      searchQuery: _searchQuery,
      tab: _selectedFilter,
      categories: _selectedCategories,
      city: _selectedCity,
      area: _selectedArea,
      priceRange: _priceRange,
      urgency: _selectedUrgency,
    );
    final memo = _filteredMemo;
    if (memo != null && key.sameAs(_filteredMemoKey)) return memo;
    final result = _computeFilteredPosts();
    _filteredMemo = result;
    _filteredMemoKey = key;
    return result;
  }

  List<PostModel> _computeFilteredPosts() {
    final filtered = _posts.where((post) {
      // Search query filter (also done server-side, but good for instant UI)
      if (_searchQuery.isNotEmpty) {
        final query = _searchQuery.toLowerCase();
        if (!post.title.toLowerCase().contains(query) &&
            !post.description.toLowerCase().contains(query) &&
            !post.category.name.toLowerCase().contains(query) &&
            !post.location.toLowerCase().contains(query)) {
          return false;
        }
      }

      // Type filter — the SAME scope the server query used, so the instant
      // client-side filter can never disagree with the page it is filtering.
      // This was a hand-written pair of tab comparisons that (like the old
      // fallback query) let job posts through on the "All" tab.
      if (!_scopeForFilter.postTypes.contains(post.type.name)) return false;

      // Status is deliberately NOT filtered here, though the QUERY filters it.
      // The query decides what enters the feed; this decides what stays visible
      // while the user looks at it. A listing that gets assigned mid-scroll must
      // render its "In Progress" badge — vanishing under the reader's thumb is
      // the worse behaviour, and openPostFromFeed already answers a closed
      // listing in place.

      // Category filter — case-insensitive, matching what the SELECTION means
      // rather than how it happens to be capitalised. The server side is an
      // exact `category = ANY(...)`, which is why the selection is resolved to
      // the corpus's own spelling before it is ever sent
      // ([Category.resolveFilterName]); folding here as well means this instant
      // client-side pass can never hide a row the server deliberately returned.
      if (_selectedCategories.isNotEmpty &&
          !_selectedCategoriesFolded.contains(post.category.name.toLowerCase())) {
        return false;
      }

      // Location filter
      if (_selectedCity.isNotEmpty &&
          !post.location.toLowerCase().contains(_selectedCity.toLowerCase())) {
        return false;
      }
      if (_selectedArea.isNotEmpty &&
          !post.location.toLowerCase().contains(_selectedArea.toLowerCase())) {
        return false;
      }

      // Price filter — applied ONLY when the slider has actually been moved,
      // which is what the server does. Applying it unconditionally meant a
      // post priced 0 ("negotiable") was returned by the query and then hidden
      // by the client the moment the minimum was above zero: a post that
      // existed, matched, and was invisible (audit §3.5).
      if (_priceRange.start > FilterSelection.priceFloor &&
          post.price < _priceRange.start) {
        return false;
      }
      if (_priceRange.end < FilterSelection.priceCeiling &&
          post.price > _priceRange.end) {
        return false;
      }

      // No difficulty filter. The client no longer asks the question and no
      // longer sends the parameter — see the filter-state declaration.

      // Urgency filter
      if (_selectedUrgency != null && post.urgency != _selectedUrgency) {
        return false;
      }

      // Rating filter REMOVED (Phase 3.2C): PostModel.rating was fabricated and is
      // no longer a trust source. Reputation is per-provider and served by the
      // backend, so a min-rating filter would need a server-side query (future
      // work) — it can't be applied synchronously against a fake post field.

      return true;
    }).toList();

    return filtered;
  }

  /// Dismiss [feature]'s error.
  ///
  /// Replaces a no-argument `clearError()` that wiped the one shared slot —
  /// which had no callers, and could not have had a correct one: "clear the
  /// error" is unanswerable when five features share the field. Clearing is now
  /// something a feature does to its own state.
  void clearError(AppFeature feature) {
    if (_errors.clear(feature)) notifyListeners();
  }

  // _distanceKm / _degToRad removed: the same haversine was written twice by
  // hand — here, to sort urgent posts, and again in UrgentRequestsScreen to
  // label them. It now lives once in utils/proximity.dart, where it is also
  // unit-testable.

  // ── Test seams ────────────────────────────────────────────────────────────
  //
  // The install/splice contract is the thing that broke, and it is a property
  // of THIS object rather than of any pure function it calls — so it has to be
  // assertable without a network, a database or a widget tree.

  @visibleForTesting
  void debugInstall(FeedSnapshot snapshot) {
    _install(snapshot);
    notifyListeners();
  }

  @visibleForTesting
  FeedSnapshot? get debugInstalled => _installed;

  /// Replaces the network half of [loadMorePosts], so the append contract (no
  /// generation bump, no append onto a replaced feed) is testable on its own.
  @visibleForTesting
  static Future<FeedPage> Function(FeedCursor cursor, Set<String> seen)?
      debugNextPage;

  @visibleForTesting
  FeedSnapshot? get debugPending => _pending;

  @visibleForTesting
  void debugSetViewerId(String? userId) => _viewerUserId = userId;

  /// The offer decision, in isolation from the load that produced the snapshot.
  @visibleForTesting
  bool debugWorthOffering(FeedSnapshot next) => _worthOffering(next);

  /// Whichever branch [loadPosts] would take for [next], without the request.
  @visibleForTesting
  void debugArrive(FeedSnapshot next, FeedInvalidation reason) {
    if (_shouldInstall(next, reason)) {
      _dropPendingFeed();
      _install(next);
    } else if (_worthOffering(next)) {
      _pending = next;
    } else {
      _dropPendingFeed();
    }
    notifyListeners();
  }
}

/// Everything [AppProvider.filteredPosts] reads, compared the way each input
/// changes: the post list and the category set by identity (both are replaced,
/// never mutated), the rest by value.
class _FilterInputs {
  final List<PostModel> posts;
  final String searchQuery;
  final String tab;
  final Set<String> categories;
  final String city;
  final String area;
  final RangeValues priceRange;
  final Urgency? urgency;

  const _FilterInputs({
    required this.posts,
    required this.searchQuery,
    required this.tab,
    required this.categories,
    required this.city,
    required this.area,
    required this.priceRange,
    required this.urgency,
  });

  bool sameAs(_FilterInputs? other) =>
      other != null &&
      identical(posts, other.posts) &&
      identical(categories, other.categories) &&
      searchQuery == other.searchQuery &&
      tab == other.tab &&
      city == other.city &&
      area == other.area &&
      priceRange == other.priceRange &&
      urgency == other.urgency;
}
