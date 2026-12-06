import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/widgets.dart';

import 'photo_urls.dart';

/// Profile photos are uploaded at up to 1024 px (professional_profile_screen)
/// and shown as 40 to 120 dp circles. Three rules, so a face is already
/// painted when its screen opens, with no initials-then-photo flicker:
///
///  1. Always through the DISK cache (CachedNetworkImageProvider). A plain
///     NetworkImage keeps nothing on disk and downloads the face again every
///     session (the job screen's "Posted by" avatar did, until 2026-12-05).
///  2. Decoded small, not at 1024 px (about 4 MB per face, which pushed faces
///     out of the in-memory cache).
///  3. ONE decode width for every small avatar, warm-up included. Flutter
///     caches a decoded image per size, so a face warmed at one width and
///     drawn at another is decoded twice, and the second decode is the
///     flicker. AppProvider warms each post's author with
///     [smallAvatarProvider] when the feed lands; the card, the job screen,
///     My providers, applicant cards and chat draw that same entry, so tapping
///     a post shows its author at once (owner report 2026-12-07).
///
/// The `?t=` on an avatar URL is set once, at upload, and stored: it changes
/// only when the photo does, so it never defeats the cache.

/// Every avatar up to this size shares one decode.
const double kSmallAvatarMaxDp = 64;

/// The shared decode width: sharp at 64 dp on a 3x screen, about 140 KB.
const int kSmallAvatarDecodeWidth = 192;

/// How many pixels wide to decode an avatar drawn [size] dp across. Small
/// avatars all use [kSmallAvatarDecodeWidth]; a large one (a profile's hero
/// photo) its own size.
int avatarDecodeWidth(BuildContext context, double size) => size <= kSmallAvatarMaxDp
    ? kSmallAvatarDecodeWidth
    : (size * (MediaQuery.maybeDevicePixelRatioOf(context) ?? 3)).ceil();

/// The image provider for a small avatar (up to [kSmallAvatarMaxDp]): the one
/// the warm-up fills and every small avatar paints. Use it for
/// CircleAvatar.backgroundImage. Needs no BuildContext, so it can be warmed
/// from a provider the moment the data arrives.
ImageProvider smallAvatarProvider(String storedUrl) => ResizeImage.resizeIfNeeded(
      kSmallAvatarDecodeWidth,
      null,
      CachedNetworkImageProvider(displayPhotoUrl(storedUrl)),
    );

/// Decode [storedUrl] into the shared small-avatar entry and wait for it, but
/// never longer than [within]. For screens opened from somewhere the feed did
/// not warm (a notification): a face already on disk decodes in a few
/// milliseconds, so the screen opens with it; a cold one is not waited for.
/// Never throws.
Future<void> warmSmallAvatar(String storedUrl, {Duration within = const Duration(milliseconds: 350)}) {
  if (storedUrl.trim().isEmpty) return Future.value();
  final done = Completer<void>();
  late final ImageStreamListener listener;
  final ImageStream stream;
  try {
    stream = smallAvatarProvider(storedUrl).resolve(ImageConfiguration.empty);
  } catch (_) {
    return Future.value();
  }
  void finish() {
    if (done.isCompleted) return;
    done.complete();
    stream.removeListener(listener);
  }

  listener = ImageStreamListener((_, __) => finish(), onError: (_, __) => finish());
  stream.addListener(listener);
  return done.future.timeout(within, onTimeout: finish);
}
