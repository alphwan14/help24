import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/widgets.dart';

import 'photo_urls.dart';

/// Profile photos are uploaded at up to 1024 px (professional_profile_screen)
/// and shown as 40 to 96 dp circles. Two rules, the same ones post photos got
/// on 2026-12-04, so a face that is on the phone already paints at once:
///
///  1. Always through the DISK cache (CachedNetworkImageProvider). A plain
///     NetworkImage keeps nothing on disk, so it downloads the photo again
///     every session and again whenever the in-memory cache lets it go. The
///     job screen's "Posted by" avatar did exactly that (found 2026-12-05).
///  2. Decoded at the size it is drawn, not 1024 px. A full decode is about
///     4 MB per face, which pushes faces out of the in-memory cache quickly,
///     so they came back through the slower path on the next screen.
///
/// The `?t=` on an avatar URL is set once, at upload, and stored: it changes
/// only when the photo does, so it never defeats the cache.

/// How many pixels wide to decode an avatar drawn [size] dp across.
int avatarDecodeWidth(BuildContext context, double size) =>
    (size * MediaQuery.devicePixelRatioOf(context)).ceil();

/// The image provider for an avatar drawn [size] dp across. Use it for
/// CircleAvatar.backgroundImage and anything else that takes a provider.
ImageProvider avatarImageProvider(BuildContext context, String storedUrl, {required double size}) =>
    ResizeImage.resizeIfNeeded(
      avatarDecodeWidth(context, size),
      null,
      CachedNetworkImageProvider(displayPhotoUrl(storedUrl)),
    );
