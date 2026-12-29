import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:help24/theme/app_theme.dart';

/// A loading ring nobody can see says nothing is happening.
///
/// A button that is working is switched off, and a switched-off button is
/// nearly white in the light theme. White rings on it were invisible, in 17
/// places, for as long as saving or sending took.
void main() {
  double luminance(Color c) => c.computeLuminance();
  double contrast(Color a, Color b) {
    final x = luminance(a) + 0.05, y = luminance(b) + 0.05;
    return math.max(x, y) / math.min(x, y);
  }

  for (final (name, theme) in [
    ('light', AppTheme.lightTheme),
    ('dark', AppTheme.darkTheme),
  ]) {
    test('$name: the ring can be seen on a button that is working', () {
      final ring = theme.progressIndicatorTheme.color!;
      final off = {WidgetState.disabled};
      for (final (button, style) in [
        ('ElevatedButton', theme.elevatedButtonTheme.style!),
        ('FilledButton', theme.filledButtonTheme.style!),
      ]) {
        final fill = Color.alphaBlend(
            style.backgroundColor!.resolve(off)!, theme.scaffoldBackgroundColor);
        expect(contrast(ring, fill), greaterThan(3), reason: button);
      }
      expect(contrast(ring, theme.scaffoldBackgroundColor), greaterThan(3));
    });

    test('$name: nothing behind the ring hides that it turns', () {
      expect(theme.progressIndicatorTheme.circularTrackColor!.a, 0);
    });
  }

  test('a ring is white only over a photo or on a button that keeps its colour',
      () {
    const allowed = {
      // Black, behind a full-screen photo.
      'lib/screens/image_viewer_screen.dart',
      // A dark veil over the profile photo.
      'lib/screens/professional_profile_screen.dart',
      // Keeps its colour while signing in.
      'lib/screens/auth_screen.dart',
    };
    final found = <String>{};
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      for (final m in RegExp(r'CircularProgressIndicator\(').allMatches(source)) {
        var depth = 1, end = m.end;
        while (depth > 0) {
          if (source[end] == '(') depth++;
          if (source[end] == ')') depth--;
          end++;
        }
        final call = source.substring(m.start, end);
        if (call.contains('Colors.white') || call.contains('contentOnAction')) {
          found.add(file.path.replaceAll(r'\', '/'));
        }
      }
    }
    expect(found, allowed);
  });
}
