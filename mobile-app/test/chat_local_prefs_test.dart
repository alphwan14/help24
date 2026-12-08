import 'package:flutter_test/flutter_test.dart';
import 'package:help24/services/chat_local_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A chat must open with "deleted for me" messages and cleared history already
// gone. It used to draw them on its first frame and remove them a moment
// later, once an async read came back (owner, 2026-12-07: nothing may change
// in front of the user). These pin the synchronous answers the chat reads.
void main() {
  setUp(() {
    ChatLocalPrefs.resetForSignOut();
  });

  test('hidden ids and the clear watermark are answered synchronously after startup', () async {
    SharedPreferences.setMockInitialValues({
      'help24_chat_hidden_chat-1': '["m1","m2"]',
      'help24_chat_cleared_chat-1': '2026-12-01T10:00:00.000Z',
      'help24_muted_chats': ['chat-1'],
    });
    expect(ChatLocalPrefs.isLoaded, isFalse);
    await ChatLocalPrefs.ensureLoaded();
    expect(ChatLocalPrefs.isLoaded, isTrue);
    expect(ChatLocalPrefs.hiddenMessageIdsSync('chat-1'), {'m1', 'm2'});
    expect(ChatLocalPrefs.clearedBeforeSync('chat-1'), DateTime.utc(2026, 12, 1, 10));
    expect(ChatLocalPrefs.isMutedSync('chat-1'), isTrue);
    expect(ChatLocalPrefs.hiddenMessageIdsSync('other'), isEmpty);
  });

  test('hiding a message updates the synchronous answer at once', () async {
    SharedPreferences.setMockInitialValues({});
    await ChatLocalPrefs.ensureLoaded();
    await ChatLocalPrefs.hideMessage('chat-1', 'm9');
    expect(ChatLocalPrefs.hiddenMessageIdsSync('chat-1'), {'m9'});
  });

  test('signing out forgets the previous account', () async {
    SharedPreferences.setMockInitialValues({'help24_chat_hidden_chat-1': '["m1"]'});
    await ChatLocalPrefs.ensureLoaded();
    ChatLocalPrefs.resetForSignOut();
    expect(ChatLocalPrefs.isLoaded, isFalse);
    expect(ChatLocalPrefs.hiddenMessageIdsSync('chat-1'), isEmpty);
  });
}
