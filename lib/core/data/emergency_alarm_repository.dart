import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'resilient_stream.dart';
import 'user_profile_provider.dart';

/// Client side of the family emergency alarm.
///
/// The table `emergency_alarms` holds one row per open emergency. A row is
/// opened by pressing EMERGENCY, re-alerted every minute by the
/// `emergency-alarm-cron` function, and closed by "I AM OKAY".
class EmergencyAlarmRepository {
  final SupabaseClient _supabase;

  EmergencyAlarmRepository(this._supabase);

  /// Opens the alarm (or reuses the one already open for this user).
  ///
  /// [source] is `sos` for the EMERGENCY button and `missed_checkin` when the
  /// button is used instead of "I am okay" on a missed check-in.
  Future<void> startAlarm({
    required String familyId,
    String source = 'sos',
    String? message,
  }) async {
    try {
      await _supabase.functions.invoke(
        'emergency-alarm',
        body: {
          'action': 'start',
          'family_id': familyId,
          'source': source,
          'message': message,
        },
      );
    } catch (e) {
      // Never block the siren/dashboard if the network hiccups.
      debugPrint('[EmergencyAlarm] start failed: $e');
    }
  }

  /// "I AM OKAY" — resolves the alarm, which stops the per-minute pushes and
  /// sends one "safe" notification to every family member.
  ///
  /// Returns true when an alarm was actually resolved.
  Future<bool> confirmSafe({
    required String familyId,
    String? alarmId,
  }) async {
    try {
      final res = await _supabase.functions.invoke(
        'emergency-alarm',
        body: {
          'action': 'resolve',
          'family_id': familyId,
          if (alarmId != null) 'alarm_id': alarmId,
        },
      );
      final data = res.data;
      final resolved = data is Map && data['resolved'] == true;
      if (resolved) {
        // Only reached when the server actually closed an open alarm, so a
        // repeated tap (which returns resolved: false) never logs a second
        // row. Reuses the existing `check_in` event type — no schema change.
        await _logAcknowledged(familyId: familyId);
      }
      return resolved;
    } catch (e) {
      debugPrint('[EmergencyAlarm] resolve failed: $e');
      return false;
    }
  }

  /// Writes the "Emergency Acknowledged" timeline entry for the person who
  /// tapped I AM OKAY. Best effort: a failure here must not undo the resolve.
  Future<void> _logAcknowledged({required String familyId}) async {
    try {
      final userId = _supabase.auth.currentUser?.id;
      if (userId == null) return;
      final profile = await _supabase
          .from('profiles')
          .select('full_name')
          .eq('id', userId)
          .maybeSingle();
      final userName =
          (profile?['full_name'] as String?)?.trim().isNotEmpty == true
          ? (profile!['full_name'] as String).trim()
          : 'A family member';
      await _supabase.from('well_events').insert({
        'family_id': familyId,
        'user_id': userId,
        'user_name': userName,
        'event_type': 'check_in',
        'title': 'Emergency Acknowledged',
        'description':
            '$userName confirmed that they are safe after triggering an '
            'emergency alert.',
        'metadata': {'status': 'resolved', 'source': 'i_am_okay'},
      });
    } catch (e) {
      debugPrint('[EmergencyAlarm] acknowledgement event failed: $e');
    }
  }

  /// Live list of open (status = 'active') alarms for the family.
  ///
  /// Everyone in the family sees the same rows: the triggerer renders an
  /// "I AM OKAY" card, everybody else sees who triggered it.
  Stream<List<Map<String, dynamic>>> streamActiveAlarms(String familyId) {
    List<Map<String, dynamic>> keepOpen(List<Map<String, dynamic>> rows) {
      return rows.where((r) => r['status'] != 'resolved').toList();
    }

    return resilientRealtimeStream<List<Map<String, dynamic>>>(
      debugLabel: 'emergency_alarms',
      realtime: () => _supabase
          .from('emergency_alarms')
          .stream(primaryKey: ['id'])
          .eq('family_id', familyId)
          .map(keepOpen),
      fetch: () async {
        final data = await _supabase
            .from('emergency_alarms')
            .select()
            .eq('family_id', familyId)
            .neq('status', 'resolved');
        return keepOpen(List<Map<String, dynamic>>.from(data));
      },
    );
  }
}

final emergencyAlarmRepositoryProvider = Provider<EmergencyAlarmRepository>(
  (ref) => EmergencyAlarmRepository(Supabase.instance.client),
);

/// Open alarms for the signed-in user's family, live.
final activeEmergencyAlarmsProvider =
    StreamProvider.autoDispose<List<Map<String, dynamic>>>((ref) async* {
  final profile = await ref.watch(currentUserProfileProvider.future);
  if (profile == null) {
    yield const <Map<String, dynamic>>[];
    return;
  }
  final repo = ref.watch(emergencyAlarmRepositoryProvider);
  yield* repo.streamActiveAlarms(profile.familyId);
});
