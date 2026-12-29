import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// One message as it is on screen right now, so a menu can dim everything
/// around it and leave it exactly where it was.
///
/// It is a picture of the bubble, not a second bubble. The menu used to build
/// its own simplified copy, which had no time and no ticks, so it was narrower
/// than the original and landed beside it: for the length of the fade the
/// message appeared twice, slightly out of place. A picture has the same
/// pixels in the same place for every kind of message, and needs nothing
/// loaded twice.
class LiftedMessage {
  LiftedMessage._({required this.bounds, ui.Image? image, Rect? imageBounds, double scale = 1})
      : _image = image,
        _imageBounds = imageBounds,
        _scale = scale;

  /// The part of the bubble that can be seen, in the overlay's coordinates.
  /// A bubble half under the header is lit only where it shows.
  final Rect bounds;

  final ui.Image? _image;
  final Rect? _imageBounds;
  final double _scale;

  /// Past this many pixels a side some phones cannot hold the picture (the
  /// A21s stops at 8192). The bubble is then dimmed with the rest.
  static const double _maxSide = 8000;

  /// The whole bubble's rectangle on screen, or null if it is not laid out.
  static Rect? boundsOf(BuildContext bubble) {
    final box = bubble.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  /// Read [bubble] off the screen, for drawing in [overlay].
  static LiftedMessage? capture(BuildContext bubble, {required RenderBox overlay}) {
    final whole = boundsOf(bubble);
    if (whole == null) return null;
    final box = bubble.findRenderObject()! as RenderBox;
    // An app-wide banner can push the overlay down from the top of the screen.
    final shift = -overlay.localToGlobal(Offset.zero);

    var seen = whole;
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport is RenderBox && (viewport as RenderBox).hasSize) {
      final v = viewport as RenderBox;
      seen = whole.intersect(v.localToGlobal(Offset.zero) & v.size);
      if (seen.width <= 0 || seen.height <= 0) return null;
    }

    // Every row of a list already has a repaint boundary, so nothing extra is
    // composited on the way here.
    final boundary = bubble.findAncestorRenderObjectOfType<RenderRepaintBoundary>();
    final scale = View.of(bubble).devicePixelRatio;
    if (boundary == null ||
        !boundary.hasSize ||
        math.max(boundary.size.width, boundary.size.height) * scale > _maxSide) {
      return LiftedMessage._(bounds: seen.shift(shift));
    }
    try {
      final at = boundary.localToGlobal(Offset.zero) + shift;
      return LiftedMessage._(
        bounds: seen.shift(shift),
        image: boundary.toImageSync(pixelRatio: scale),
        // On a whole pixel, or the text would soften as it is lifted.
        imageBounds: Offset(
              (at.dx * scale).roundToDouble() / scale,
              (at.dy * scale).roundToDouble() / scale,
            ) &
            boundary.size,
        scale: scale,
      );
    } catch (_) {
      // Nothing to lift. The menu still opens, over a dimmed message.
      return LiftedMessage._(bounds: seen.shift(shift));
    }
  }

  /// The bubble, to be placed in a [Stack] that fills the overlay.
  Widget? build() {
    final image = _image;
    final at = _imageBounds;
    if (image == null || at == null) return null;
    return Positioned.fromRect(
      rect: bounds,
      child: ClipRect(
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fromRect(
              rect: at.shift(-bounds.topLeft),
              child: RawImage(image: image, scale: _scale, fit: BoxFit.fill),
            ),
          ],
        ),
      ),
    );
  }

  void dispose() => _image?.dispose();
}
