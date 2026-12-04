import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'feed_images.dart';
import 'photo_urls.dart';

/// A post's photos at full size: the post header and the full-screen gallery.
///
/// The goal is a gallery app's feel: tap a photo and it is there. Three
/// things make that true:
///
///  1. **Nothing waits on a spinner.** While the full photo is read and
///     decoded, the card's thumbnail stands in ([PostPhotoPlaceholder]). The
///     feed already decoded it, so it paints in the first frame, and the sharp
///     photo replaces it a moment later. A spinner appears only if neither is
///     ready after a short delay (a slow first download).
///  2. **Opening a post decodes all its photos** ([warmPostPhotos]), so the
///     gallery opens and swipes from memory, not from disk.
///  3. **The feed downloads first photos in the background**
///     ([prefetchPostPhotos]), so a post opened from Discover usually has its
///     photo on the phone before the tap. Fewer on mobile data than on Wi-Fi.
///
/// Every provider here is keyed on the shown URL (utils/photo_urls.dart), the
/// same key the widgets build, or the warm-up is wasted.

/// The full-size image provider for a stored post photo URL.
ImageProvider postPhotoProvider(String storedUrl) =>
    CachedNetworkImageProvider(displayPhotoUrl(storedUrl));

/// Decode every photo of a post into the image cache. Called when the post
/// opens, so the full-screen gallery never waits. Never throws.
void warmPostPhotos(BuildContext context, Iterable<String> storedUrls) {
  for (final url in storedUrls) {
    if (url.isEmpty) continue;
    unawaited(precacheImage(postPhotoProvider(url), context, onError: (_, __) {}));
  }
}

/// Download the FIRST photo of each post to disk (no decode), so opening the
/// post finds it on the phone. A handful on mobile data, more on Wi-Fi; two at
/// a time so the feed's own thumbnails are never starved. Never throws.
Future<void> prefetchPostPhotos(Iterable<String> firstPhotoUrls) async {
  final urls = firstPhotoUrls.where((u) => u.isNotEmpty).toList();
  if (urls.isEmpty) return;
  final unmetered = await _isUnmetered();
  final wanted = urls
      .take(unmetered ? _perCallUnmetered : _perCallMetered)
      .map(displayPhotoUrl)
      .where(_prefetched.add)
      .toList();
  _queue.addAll(wanted);
  _drain();
}

const int _perCallUnmetered = 12;
const int _perCallMetered = 4;
const int _concurrent = 2;

/// Shown URLs already asked for this session: each costs at most one disk
/// check per session, however often its card scrolls by.
final Set<String> _prefetched = <String>{};
final List<String> _queue = <String>[];
int _running = 0;

void _drain() {
  while (_running < _concurrent && _queue.isNotEmpty) {
    final url = _queue.removeAt(0);
    _running++;
    // The same cache manager and key CachedNetworkImageProvider uses, so the
    // gallery's disk lookup finds this file. A cached file is returned without
    // a download.
    DefaultCacheManager().getSingleFile(url).then((_) {}, onError: (_) {}).whenComplete(() {
      _running--;
      _drain();
    });
  }
}

Future<bool> _isUnmetered() async {
  try {
    final results = await Connectivity().checkConnectivity();
    return results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet);
  } catch (_) {
    return false;
  }
}

@visibleForTesting
void resetPostPhotoPrefetch() {
  _prefetched.clear();
  _queue.clear();
  _running = 0;
}

/// What shows while a post photo is still loading: the feed card's thumbnail,
/// already decoded, filling the same box the photo will. Where there is no
/// thumbnail either, a spinner, and only after [spinnerDelay] so a photo that
/// arrives quickly never flashes one.
class PostPhotoPlaceholder extends StatelessWidget {
  const PostPhotoPlaceholder({
    super.key,
    required this.storedUrl,
    required this.fit,
    this.spinnerColor,
  });

  final String storedUrl;
  final BoxFit fit;
  final Color? spinnerColor;

  static const Duration spinnerDelay = Duration(milliseconds: 400);

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: Image(
        image: feedThumbProvider(feedCardImageUrl(storedUrl)),
        fit: fit,
        gaplessPlayback: true,
        // Not ready in the first frame: nothing yet, then a spinner.
        frameBuilder: (context, child, frame, sync) =>
            frame == null && !sync ? _DelayedSpinner(color: spinnerColor) : child,
        errorBuilder: (_, __, ___) => _DelayedSpinner(color: spinnerColor),
      ),
    );
  }
}

class _DelayedSpinner extends StatefulWidget {
  const _DelayedSpinner({this.color});
  final Color? color;

  @override
  State<_DelayedSpinner> createState() => _DelayedSpinnerState();
}

class _DelayedSpinnerState extends State<_DelayedSpinner> {
  bool _show = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(PostPhotoPlaceholder.spinnerDelay, () {
      if (mounted) setState(() => _show = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_show) return const SizedBox.shrink();
    return Center(
      child: SizedBox(
        width: 24,
        height: 24,
        child: CircularProgressIndicator(strokeWidth: 2, color: widget.color),
      ),
    );
  }
}
