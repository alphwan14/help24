import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/widgets/zoomable_image.dart';

// Owner report (2026-12-14): double-tap zoomed a photo, two fingers did not.
// The photo sits inside something that also reads drags (the post gallery's
// page swipe, the viewer's drag-to-dismiss), which stood down only once the
// photo was already zoomed, so a pinch starting at normal size was taken by
// the swipe. These pinch over exactly that setup.

Widget gallery({required ValueChanged<bool> onStandDown, required ValueNotifier<bool> zoomed}) {
  return MaterialApp(
    home: ValueListenableBuilder<bool>(
      valueListenable: zoomed,
      builder: (context, isZoomed, _) => PageView(
        physics: isZoomed ? const NeverScrollableScrollPhysics() : null,
        children: [
          for (var i = 0; i < 2; i++)
            ZoomableImage(
              onZoomChanged: (z) {
                zoomed.value = z;
                onStandDown(z);
              },
              child: const Center(child: SizedBox(width: 300, height: 300, child: ColoredBox(color: Colors.blue))),
            ),
        ],
      ),
    ),
  );
}

void main() {
  testWidgets('a second finger tells the parent to stand down at once', (tester) async {
    final events = <bool>[];
    await tester.pumpWidget(gallery(onStandDown: events.add, zoomed: ValueNotifier(false)));
    final center = tester.getCenter(find.byType(ZoomableImage).first);
    final a = await tester.startGesture(center - const Offset(30, 0), pointer: 1);
    await tester.pump();
    expect(events, isEmpty, reason: 'one finger is a swipe; the gallery keeps it');
    final b = await tester.startGesture(center + const Offset(30, 0), pointer: 2);
    await tester.pump();
    expect(events, [true]);
    await a.up();
    await b.up();
    await tester.pump();
    expect(events, [true, false], reason: 'fingers off and not zoomed: the swipe is back');
    // Let the double-tap recognizer's wait run out.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('pinching out over a swipeable gallery zooms the photo', (tester) async {
    final zoomed = ValueNotifier(false);
    await tester.pumpWidget(gallery(onStandDown: (_) {}, zoomed: zoomed));
    final center = tester.getCenter(find.byType(ZoomableImage).first);
    final a = await tester.startGesture(center - const Offset(20, 0), pointer: 1);
    final b = await tester.startGesture(center + const Offset(20, 0), pointer: 2);
    await tester.pump();
    for (var i = 1; i <= 10; i++) {
      await a.moveTo(center - Offset(20.0 + i * 12, 0));
      await b.moveTo(center + Offset(20.0 + i * 12, 0));
      await tester.pump();
    }
    await a.up();
    await b.up();
    await tester.pumpAndSettle();

    final viewer = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer).first);
    expect(viewer.transformationController!.value.getMaxScaleOnAxis(), greaterThan(1.5));
    expect(zoomed.value, isTrue, reason: 'still zoomed after the fingers lift: the swipe stays off');
    // And the gallery did not move to the next photo.
    expect(find.byType(PageView), findsOneWidget);
  });

  // How people actually pinch: one finger rests, the other moves away on a
  // diagonal. The symmetric pinch above cancels out in a drag recognizer, so
  // it never showed the bug; this one did.
  Future<double> anchoredPinch(WidgetTester tester) async {
    final center = tester.getCenter(find.byType(ZoomableImage).first);
    final a = await tester.startGesture(center, pointer: 1);
    await tester.pump(const Duration(milliseconds: 30));
    final b = await tester.startGesture(center + const Offset(40, 40), pointer: 2);
    await tester.pump(const Duration(milliseconds: 30));
    for (var i = 1; i <= 12; i++) {
      await b.moveTo(center + Offset(40.0 + i * 10, 40.0 + i * 14));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await a.up();
    await b.up();
    await tester.pumpAndSettle();
    final viewer = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer).first);
    return viewer.transformationController!.value.getMaxScaleOnAxis();
  }

  testWidgets('an anchored pinch zooms inside the swipeable gallery', (tester) async {
    await tester.pumpWidget(gallery(onStandDown: (_) {}, zoomed: ValueNotifier(false)));
    expect(await anchoredPinch(tester), greaterThan(1.3));
  });

  testWidgets('an anchored pinch zooms inside a drag-down-to-close viewer', (tester) async {
    var zoomed = false;
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) => GestureDetector(
          onVerticalDragUpdate: zoomed ? null : (_) {},
          onVerticalDragEnd: zoomed ? null : (_) {},
          child: ZoomableImage(
            onZoomChanged: (z) => setState(() => zoomed = z),
            child: const Center(child: SizedBox(width: 300, height: 300, child: ColoredBox(color: Colors.blue))),
          ),
        ),
      ),
    ));
    expect(await anchoredPinch(tester), greaterThan(1.3));
  });
}
