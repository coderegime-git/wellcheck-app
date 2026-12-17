import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:well_check_v3/core/data/emergency_alarm_repository.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/core/notifications/emergency_alarm_service.dart';

/// Red card shown on every family dashboard while an emergency alarm is open.
///
/// * The person who pressed EMERGENCY gets the "I AM OKAY" button.
/// * Everybody else sees who triggered it and that the family is being alerted
///   every minute until that person confirms they are safe.
///
/// It also loops the siren while the card is on screen; the per-minute push
/// from `emergency-alarm-cron` is what keeps the phone ringing when the app is
/// closed.
class EmergencyAlarmCard extends ConsumerStatefulWidget {
  const EmergencyAlarmCard({super.key});

  @override
  ConsumerState<EmergencyAlarmCard> createState() => _EmergencyAlarmCardState();
}

class _EmergencyAlarmCardState extends ConsumerState<EmergencyAlarmCard> {
  Timer? _ticker;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Re-render once a second so the elapsed time keeps counting.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    EmergencyAlarmService.instance.stop();
    super.dispose();
  }

  String _elapsed(Map<String, dynamic> alarm) {
    final created = DateTime.tryParse('${alarm['created_at']}')?.toLocal();
    if (created == null) return '';
    final diff = DateTime.now().difference(created);
    final minutes = diff.inMinutes;
    if (minutes < 1) return 'just now';
    if (minutes < 60) return '$minutes min ago';
    final hours = diff.inHours;
    final rest = minutes % 60;
    return '${hours}h ${rest}m ago';
  }

  Future<void> _confirmSafe(Map<String, dynamic> alarm) async {
    if (_busy) return;
    setState(() => _busy = true);
    final profile = await ref.read(currentUserProfileProvider.future);
    if (profile == null) {
      if (mounted) setState(() => _busy = false);
      return;
    }

    final ok = await ref
        .read(emergencyAlarmRepositoryProvider)
        .confirmSafe(
          familyId: profile.familyId,
          alarmId: alarm['id'] as String?,
        );

    if (!mounted) return;
    setState(() => _busy = false);

    if (ok) {
      await EmergencyAlarmService.instance.stop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('✅ Marked safe — your family has been told.'),
          backgroundColor: ShieldColors.safeZoneGreen,
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not reach the server. Please try again.'),
          backgroundColor: Colors.orange,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(currentUserProfileProvider).value;
    final alarms = ref.watch(activeEmergencyAlarmsProvider).value;
    final open = alarms ?? const <Map<String, dynamic>>[];

    // Ring while somebody else's alarm is open, silence as soon as they are
    // all resolved. The person who pressed EMERGENCY does not need their own
    // phone ringing at them — they only get the "I AM OKAY" card.
    ref.listen<AsyncValue<List<Map<String, dynamic>>>>(
      activeEmergencyAlarmsProvider,
      (previous, next) {
        final list = next.value ?? const <Map<String, dynamic>>[];
        final someoneElseNeedsHelp = list.any(
          (alarm) => alarm['triggered_by'] != profile?.userId,
        );
        if (someoneElseNeedsHelp) {
          EmergencyAlarmService.instance.start();
        } else {
          EmergencyAlarmService.instance.stop();
        }
      },
    );

    if (open.isEmpty) return const SizedBox.shrink();

    return Column(
      children: [
        for (final alarm in open) ...[
          _alarmTile(alarm, profile),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  Widget _alarmTile(Map<String, dynamic> alarm, UserProfile? profile) {
    final isMine = profile != null && alarm['triggered_by'] == profile.userId;
    final name =
        (alarm['triggered_by_name'] as String?)?.trim().isNotEmpty == true
        ? (alarm['triggered_by_name'] as String).trim()
        : 'A family member';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
      decoration: BoxDecoration(
        color: ShieldColors.urgentRed,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: ShieldColors.urgentRed.withValues(alpha: 0.35),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.sos, color: Colors.white, size: 26),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isMine ? 'EMERGENCY ALERT SENT' : '🆘 $name NEEDS HELP',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            isMine
                ? 'Your family is being alerted every minute until you confirm '
                      'that you are safe.'
                : '$name triggered an emergency. Every family member is alerted '
                      'every minute until they confirm they are safe.',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const Icon(
                Icons.schedule,
                color: Colors.white70,
                size: 16,
              ),
              const SizedBox(width: 6),
              Text(
                'Raised ${_elapsed(alarm)}',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          if (isMine) ...[
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              height: 54,
              child: ElevatedButton.icon(
                onPressed: _busy ? null : () => _confirmSafe(alarm),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: ShieldColors.urgentRed,
                  disabledBackgroundColor: Colors.white70,
                  shape: RoundedRectangleBorder(
                    borderRadius: ShieldDesign.roundedTwelve,
                  ),
                ),
                icon: _busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.check_circle),
                label: const Text(
                  'I AM OKAY',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
