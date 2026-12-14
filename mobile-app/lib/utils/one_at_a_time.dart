/// ONE TAP, ONE ACTION, HOWEVER SLOW THE NETWORK IS.
///
/// Owner report from the S20+ (2026-12-14): on a slow connection "View
/// request" was tapped several times; each tap fetched the job and, when the
/// network came back, each one pushed the job page, six copies deep. Any
/// handler that waits on the network before it navigates or writes has the
/// same shape, payments included.
///
/// [OneAtATime.run] keys an action by WHAT it does ("open post X", "pay for
/// post X", "accept request X"). While a run for that key is in flight, more
/// runs for it are ignored and return null. For a navigation, keep the push
/// INSIDE the run (await it), so the key stays held while that screen is
/// open and a tap that slips through underneath cannot open it twice.
///
/// Keys are app-wide on purpose: the same job opened from a notification and
/// from a chat at once is still one page.
class OneAtATime {
  OneAtATime._();

  static final Set<String> _running = {};

  /// Whether [key] is in flight (to show a control as busy).
  static bool isRunning(String key) => _running.contains(key);

  /// Runs [task] unless a run for [key] is already in flight, in which case
  /// nothing happens and null is returned. Errors propagate to the caller
  /// that started the run; the key is always released.
  static Future<T?> run<T>(String key, Future<T> Function() task) async {
    if (!_running.add(key)) return null;
    try {
      return await task();
    } finally {
      _running.remove(key);
    }
  }

  /// Test seam.
  static void resetForTest() => _running.clear();
}
