import 'package:flutter_test/flutter_test.dart';
import 'package:help24/providers/app_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Regression suite: A POST YOU APPLIED TO SAYS SO THE MOMENT IT OPENS.
///
/// Post detail used to start at "not applied" and ask the server after it
/// opened, so every applied post showed "Offer Service" for a round trip and
/// then flipped to "You already applied". It now reads AppProvider's applied
/// set, which is on disk per account, and holds its action bar empty only
/// while that set has never been read ([AppProvider.appliedStateKnown]).
///
/// Supabase is not initialised in tests, so the server query always fails
/// here. That is the case worth pinning anyway: a failed load must never be
/// mistaken for "applied to nothing".
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const key = 'help24_applied_posts_u1';

  test('nothing is known before the set has been read', () {
    SharedPreferences.setMockInitialValues({});
    final p = AppProvider();
    addTearDown(p.dispose);
    expect(p.appliedStateKnown('u1'), isFalse);
    expect(p.hasAppliedTo('a'), isFalse);
  });

  test('the disk copy answers at once, even when the server is unreachable',
      () async {
    SharedPreferences.setMockInitialValues({
      key: ['a', 'b'],
    });
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    expect(p.appliedStateKnown('u1'), isTrue);
    expect(p.hasAppliedTo('a'), isTrue);
    expect(p.hasAppliedTo('c'), isFalse);
  });

  test('an empty disk copy is a real answer: applied to nothing', () async {
    SharedPreferences.setMockInitialValues({key: <String>[]});
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    expect(p.appliedStateKnown('u1'), isTrue);
  });

  test('no disk copy and a failed query stays unknown, never "nothing"',
      () async {
    SharedPreferences.setMockInitialValues({});
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    expect(p.appliedStateKnown('u1'), isFalse);
  });

  test('the set is per account', () async {
    SharedPreferences.setMockInitialValues({
      key: ['a'],
    });
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    expect(p.appliedStateKnown('u2'), isFalse);
  });

  test('an apply is saved, so the next launch knows it', () async {
    SharedPreferences.setMockInitialValues({
      key: ['a'],
    });
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    p.markApplied('b');
    expect(p.hasAppliedTo('b'), isTrue);
    await Future<void>.delayed(Duration.zero);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(key)?.toSet(), {'a', 'b'});
  });

  test('an apply before the set is known is shown but not saved alone',
      () async {
    // Saving {b} here would tell the next launch "applied to b and nothing
    // else", hiding every earlier application behind an "Offer Service".
    SharedPreferences.setMockInitialValues({});
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    p.markApplied('b');
    expect(p.hasAppliedTo('b'), isTrue);
    await Future<void>.delayed(Duration.zero);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(key), isNull);
  });

  test('signing out forgets the set and its known state', () async {
    SharedPreferences.setMockInitialValues({
      key: ['a'],
    });
    final p = AppProvider();
    addTearDown(p.dispose);
    await p.loadMyApplications('u1');
    await p.loadMyApplications(null);
    expect(p.appliedStateKnown('u1'), isFalse);
    expect(p.hasAppliedTo('a'), isFalse);
  });
}
