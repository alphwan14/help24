import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/utils/feed_images.dart';
import 'package:help24/utils/photo_urls.dart';
import 'package:help24/utils/post_photos.dart';

void main() {
  const photo = 'https://example.com/storage/v1/object/public/post-images/posts/a.jpg';

  setUp(resetFeedThumbMemory);

  test('the full-size provider is keyed on the shown URL, like the gallery widget', () {
    expect(postPhotoProvider(photo), CachedNetworkImageProvider(displayPhotoUrl(photo)));
  });

  testWidgets('the placeholder paints the exact image the feed card already decoded', (tester) async {
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: SizedBox(
        width: 300,
        height: 200,
        child: PostPhotoPlaceholder(storedUrl: photo, fit: BoxFit.cover),
      ),
    ));
    final images = tester.widgetList<Image>(find.byType(Image)).map((i) => i.image).toList();
    expect(images, contains(feedThumbProvider(feedCardImageUrl(photo))),
        reason: 'a different key misses the memory cache and the spinner comes back');
  });

  testWidgets('no spinner flashes for a photo that arrives quickly', (tester) async {
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: PostPhotoPlaceholder(storedUrl: photo, fit: BoxFit.contain),
    ));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump(PostPhotoPlaceholder.spinnerDelay + const Duration(milliseconds: 50));
    expect(find.byType(CircularProgressIndicator), findsOneWidget,
        reason: 'only a genuinely slow load earns a spinner');
  });
}
