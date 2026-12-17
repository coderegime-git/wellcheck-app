import 'package:flutter/foundation.dart';

/// Wraps a Supabase realtime stream so screens keep their data even when the
/// realtime channel cannot connect.
///
/// `SupabaseStreamBuilder` emits a `RealtimeSubscribeException` when the
/// channel times out (common on flaky networks and when the app comes back
/// from the background). Left unhandled, that error escapes to the zone as an
/// unhandled exception and the screen silently loses its rows (for example the
/// check-in countdown card disappears).
///
/// This helper emits [fetch]'s current rows first, then live rows while the
/// channel is healthy, and falls back to polling [fetch] every [pollInterval]
/// if the channel fails to subscribe or errors out.
Stream<T> resilientRealtimeStream<T>({
  required Stream<T> Function() realtime,
  required Future<T> Function() fetch,
  Duration pollInterval = const Duration(seconds: 20),
  String debugLabel = 'realtime',
}) async* {
  try {
    yield await fetch();
  } catch (e) {
    debugPrint('[$debugLabel] initial fetch failed: $e');
  }

  try {
    yield* realtime();
    return;
  } catch (e) {
    debugPrint('[$debugLabel] subscription failed, polling instead: $e');
  }

  while (true) {
    await Future.delayed(pollInterval);
    try {
      yield await fetch();
    } catch (e) {
      debugPrint('[$debugLabel] poll failed: $e');
    }
  }
}
