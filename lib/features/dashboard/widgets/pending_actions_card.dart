// import 'package:battery_plus/battery_plus.dart';
// import 'package:flutter/material.dart';
// import 'package:flutter_riverpod/flutter_riverpod.dart';
// import 'package:supabase_flutter/supabase_flutter.dart';
// import 'package:well_check_v3/core/design/shield_theme.dart';
// import 'package:well_check_v3/core/data/user_profile_provider.dart';
// import 'package:well_check_v3/core/data/medication_provider.dart';
// import 'package:intl/intl.dart';
//
// import '../../../main.dart';
//
// class PendingActionsCard extends ConsumerWidget {
//   const PendingActionsCard({super.key});
//
//   Future<void> _logDose(
//     BuildContext context,
//     WidgetRef ref,
//     Medication med,
//     String userId,
//     String familyId,
//   ) async {
//     final now = DateTime.now().toUtc();
//     try {
//       await Supabase.instance.client.from('dose_logs').insert({
//         'medication_id': med.id,
//         'user_id': userId,
//         'family_id': familyId,
//         'scheduled_at': now.toIso8601String(),
//         'taken_at': now.toIso8601String(),
//         'status': 'taken',
//       });
//       int batteryLevel =
//           100; // Safe default for simulators and aggressive background iOS policies
//       try {
//         final battery = Battery();
//         batteryLevel = await battery.batteryLevel;
//       } catch (e) {
//         debugPrint(
//           'Battery info not available over isolate, using default: $e',
//         );
//       }
//       final profile = await ref.read(currentUserProfileProvider.future);
//       await logWellEvent(Supabase.instance.client, {
//         'family_id': familyId,
//         'user_id': userId,
//         'event_type': 'medication_logged',
//         'title': 'Medication Taken',
//         'battery_level': batteryLevel,
//         'description':
//             '${profile?.fullName ?? 'User'} logged ${med.medicationName} (${med.dosage})',
//       });
//
//       if (context.mounted) {
//         ScaffoldMessenger.of(context).showSnackBar(
//           SnackBar(
//             content: Text('✓ Logged ${med.medicationName}. Great job!'),
//             backgroundColor: ShieldColors.safeZoneGreen,
//           ),
//         );
//       }
//     } catch (e) {
//       if (context.mounted) {
//         ScaffoldMessenger.of(
//           context,
//         ).showSnackBar(SnackBar(content: Text('Failed to log dose: $e')));
//       }
//     }
//   }
//
//   @override
//   Widget build(BuildContext context, WidgetRef ref) {
//     final profileAsync = ref.watch(currentUserProfileProvider);
//     final profile = profileAsync.value;
//
//     if (profile == null) return const SizedBox.shrink();
//
//     final medicationsAsync = ref.watch(familyMedicationsProvider);
//     return medicationsAsync.when(
//       data: (meds) {
//         // Find medications assigned to ME that are active
//         final myMeds = meds
//             .where(
//               (m) =>
//                   m.isActive &&
//                   m.assignedTo == profile.userId &&
//                   m.scheduleTimes.isNotEmpty,
//             )
//             .toList();
//
//         if (myMeds.isEmpty) return const SizedBox.shrink();
//
//         return Column(
//           crossAxisAlignment: CrossAxisAlignment.start,
//           mainAxisSize: MainAxisSize.min,
//           children: myMeds.map((med) {
//             return _ActionItemConsumer(
//               med: med,
//               userId: profile.userId,
//               familyId: profile.familyId,
//               onLogDose: () =>
//                   _logDose(context, ref, med, profile.userId, profile.familyId),
//             );
//           }).toList(),
//         );
//       },
//       loading: () => const SizedBox.shrink(),
//       error: (_, __) => const SizedBox.shrink(),
//     );
//   }
// }
//
// class _ActionItemConsumer extends ConsumerWidget {
//   final Medication med;
//   final String userId;
//   final String familyId;
//   final VoidCallback onLogDose;
//
//   const _ActionItemConsumer({
//     required this.med,
//     required this.userId,
//     required this.familyId,
//     required this.onLogDose,
//   });
//
//   @override
//   Widget build(BuildContext context, WidgetRef ref) {
//     final doseLogsAsync = ref.watch(doseLogsProvider(med.id));
//     final nextDose = med.nextDoseToday;
//     ref.invalidate(doseLogsProvider);
//
//     // We only want to show the prompt if they are scheduled today
//     if (nextDose == null) return const SizedBox.shrink();
//
//     return doseLogsAsync.when(
//       data: (logs) {
//         final now = DateTime.now();
//         // final isTakenToday = logs.any(
//         //   (log) =>
//         //       log.status == 'taken' &&
//         //       log.takenAt != null &&
//         //       log.takenAt!.year == now.year &&
//         //       log.takenAt!.month == now.month &&
//         //       log.takenAt!.day == now.day,
//         // );
//         final medicationLogs = logs
//             .where((log) => log.medicationId == med.id)
//             .toList();
//
//         medicationLogs.sort((a, b) => b.scheduledAt!.compareTo(a.scheduledAt!));
//
//         final latestLog = medicationLogs.isNotEmpty
//             ? medicationLogs.first
//             : null;
//
//         final isTakenToday = latestLog?.status == 'taken';
//         final isMissed = latestLog?.status == 'missed';
//         // print(isMissed);
//         // print("isMissed");
//         // print("isMissed");
//         if (isTakenToday) return const SizedBox.shrink(); // Already taken!
//
//         final diff = nextDose.difference(now).inMinutes;
//         // Prompt them if overdue or if due within the next hour
//         if (diff > 60) return const SizedBox.shrink();
//
//         final isOverdue = diff < 0;
//
//         return Container(
//           margin: const EdgeInsets.only(bottom: 16),
//           padding: const EdgeInsets.all(16),
//           decoration: BoxDecoration(
//             color: isOverdue
//                 ? ShieldColors.alertRed.withValues(alpha: 0.1)
//                 : Colors.amber.shade50,
//             border: Border.all(
//               color: isOverdue ? ShieldColors.alertRed : Colors.amber,
//               width: 1.5,
//             ),
//             borderRadius: ShieldDesign.roundedTwelve,
//           ),
//           child: Column(
//             crossAxisAlignment: CrossAxisAlignment.start,
//             children: [
//               Row(
//                 children: [
//                   Icon(
//                     Icons.warning_amber_rounded,
//                     color: isOverdue
//                         ? ShieldColors.alertRed
//                         : Colors.amber.shade700,
//                   ),
//                   const SizedBox(width: 8),
//                   Text(
//                     'ACTION REQUIRED',
//                     style: TextStyle(
//                       color: isOverdue
//                           ? ShieldColors.alertRed
//                           : Colors.amber.shade800,
//                       fontWeight: FontWeight.bold,
//                       fontSize: 12,
//                       letterSpacing: 1.2,
//                     ),
//                   ),
//                 ],
//               ),
//               const SizedBox(height: 12),
//               Text(
//                 'Time to take ${med.medicationName}',
//                 style: const TextStyle(
//                   fontWeight: FontWeight.bold,
//                   fontSize: 16,
//                   color: ShieldColors.textBody,
//                 ),
//               ),
//               Text(
//                 '${med.dosage} · Scheduled for ${DateFormat.jm().format(nextDose)}',
//                 style: const TextStyle(color: Colors.black87),
//               ),
//               if (med.instructions?.isNotEmpty == true)
//                 Padding(
//                   padding: const EdgeInsets.only(top: 4.0),
//                   child: Text(
//                     med.instructions!,
//                     style: const TextStyle(
//                       fontStyle: FontStyle.italic,
//                       color: Colors.black54,
//                     ),
//                   ),
//                 ),
//               const SizedBox(height: 16),
//               SizedBox(
//                 width: double.infinity,
//                 child: ElevatedButton.icon(
//                   onPressed: onLogDose,
//                   style: ElevatedButton.styleFrom(
//                     backgroundColor: ShieldColors.activeTeal,
//                     foregroundColor: Colors.white,
//                     shape: RoundedRectangleBorder(
//                       borderRadius: ShieldDesign.roundedTwelve,
//                     ),
//                     padding: const EdgeInsets.symmetric(vertical: 12),
//                   ),
//                   icon: const Icon(Icons.check_circle, size: 20),
//                   label: const Text(
//                     'I Took This',
//                     style: TextStyle(fontWeight: FontWeight.bold),
//                   ),
//                 ),
//               ),
//             ],
//           ),
//         );
//       },
//       loading: () => const SizedBox.shrink(),
//       error: (_, __) => const SizedBox.shrink(),
//     );
//   }
// }
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';
import 'package:well_check_v3/core/data/medication_provider.dart';
import 'package:intl/intl.dart';

import '../../../main.dart';
import '../../../services/dose_live_activity_service.dart';
import '../../../services/dose_logging_service.dart';
import '../../../services/dose_notification_service.dart';

Future<String?> _askReason(BuildContext context) {
  const reasons = [
    'Felt unwell / side effects',
    'Forgot',
    'Ran out of medication',
    'Doctor advised to skip',
    'Other',
  ];
  String? selected;
  final controller = TextEditingController();

  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        final isOther = selected == 'Other';
        final canSubmit =
            selected != null && (!isOther || controller.text.trim().isNotEmpty);

        return Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            16,
            16,
            16 + MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Why was it not taken?',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: reasons
                    .map(
                      (r) => ChoiceChip(
                        label: Text(r),
                        selected: selected == r,
                        onSelected: (_) => setSheet(() => selected = r),
                      ),
                    )
                    .toList(),
              ),
              if (isOther) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  maxLines: 2,
                  onChanged: (_) => setSheet(() {}),
                  decoration: const InputDecoration(
                    hintText: 'Enter reason',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: canSubmit
                      ? () => Navigator.pop(
                          ctx,
                          isOther ? controller.text.trim() : selected,
                        )
                      : null,
                  child: const Text('Save'),
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}

class PendingActionsCard extends ConsumerStatefulWidget {
  const PendingActionsCard({super.key});

  @override
  ConsumerState<PendingActionsCard> createState() => _PendingActionsCardState();
}

class _PendingActionsCardState extends ConsumerState<PendingActionsCard> {
  @override
  void initState() {
    super.initState();
    DoseNotificationService.instance.onAction = (medId, action) async {
      if (!mounted) return;

      final profile = await ref.read(currentUserProfileProvider.future);
      final meds = await ref.read(familyMedicationsProvider.future);
      if (profile == null) return;

      final med = meds.where((m) => m.id == medId).firstOrNull;
      if (med == null) return;

      if (action == 'log') {
        await _logDose(context, ref, med, profile.userId, profile.familyId);
      } else {
        //   await _logNotTaken(context, ref, med, profile.userId, profile.familyId);
        final reason = await _askReason(context); // see step 3
        if (reason == null || !mounted) return;
        await _logNotTaken(context, ref, med, reason);
      }
    };
  }

  @override
  void dispose() {
    DoseNotificationService.instance.onAction = null;
    super.dispose();
  }

  Future<void> _logNotTaken(
    BuildContext context,
    WidgetRef ref,
    Medication med,
    String reason, {
    DateTime? doseScheduledAt,
  }) async {
    try {
      final profile = await ref.read(currentUserProfileProvider.future);
      if (profile == null) return;

      final supabase = Supabase.instance.client;

      final outcome = await DoseLoggingService.logNotTaken(
        med: med,
        familyId: profile.familyId,
        reason: reason,
        doseScheduledAt: doseScheduledAt,
      );
      if (!outcome.didLog) return;

      final nowLocal = DateTime.now();
      final doseLocal = outcome.scheduledAt.toLocal();
      final doseLabel = DateFormat('d MMM yyyy, h:mm a').format(doseLocal);
      final acknowledgedLabel = DateFormat(
        'd MMM yyyy, h:mm a',
      ).format(nowLocal);
      final dosageSuffix = med.dosage.isEmpty ? '' : ' (${med.dosage})';
      // Spell out what the dated dose was, so family isn't left guessing
      // whether the acknowledgement is for a missed or an upcoming dose.
      final isAsNeeded = med.recurrence == 'as_needed';
      final doseLineLabel = isAsNeeded
          ? 'Dose'
          : (doseLocal.isBefore(nowLocal) ? 'Missed dose' : 'Scheduled dose');

      await logWellEvent(supabase, {
        'family_id': profile.familyId,
        'user_id': profile.userId,
        'user_name': profile.fullName,
        'event_type': 'medication_not_taken',
        'title': doseLineLabel == 'Missed dose'
            ? 'Missed Dose'
            : 'Dose Not Taken',
        'description':
            '${profile.fullName ?? 'Someone'} marked ${med.medicationName}$dosageSuffix as not taken ($reason) · $doseLineLabel: $doseLabel · Acknowledged: $acknowledgedLabel',
      });

      ref.invalidate(doseLogsProvider(med.id));
      ref.invalidate(allDoseLogsProvider);
      ref.invalidate(familyMedicationsProvider);

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${med.medicationName} marked as not taken.')),
        );
      }
      await DoseNotificationService.instance.cancelMedication(med.id);
      //await DoseLiveActivityService.instance.end(med.id);
      await DoseLiveActivityService.instance.reschedule(med, takenToday: true);
      // Notify family (same pattern as _logDose)
      final members = await supabase
          .from('family_members')
          .select('user_id, role')
          .eq('family_id', profile.familyId);

      for (final m in members) {
        final targetUserId = m['user_id'];
        final role = (m['role'] as String?)?.toLowerCase().trim() ?? '';
        // Medication notifications only go to the leader and co-monitor.
        if (targetUserId == profile.userId) continue;
        if (role != 'leader' && role != 'monitor') continue;
        try {
          await supabase.functions.invoke(
            'push-router',
            body: {
              "target_user_id": targetUserId,
              "title": doseLineLabel == 'Missed dose'
                  ? "Missed Dose"
                  : "Dose Not Taken",
              "body":
                  "${profile.fullName ?? 'Someone'} marked ${med.medicationName}$dosageSuffix as not taken ($reason)\n$doseLineLabel: $doseLabel\nAcknowledged: $acknowledgedLabel",
              "action": "not_taken",
            },
          );
        } catch (e) {
          debugPrint("Push failed: $e");
        }
      }
    } catch (e) {
      debugPrint('[Medication] Error logging not taken: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Error saving reason'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> _logDose(
    BuildContext context,
    WidgetRef ref,
    Medication med,
    String userId,
    String familyId, {
    DateTime? doseScheduledAt,
  }) async {
    try {
      final profile = await ref.read(currentUserProfileProvider.future);
      if (profile == null) return;

      final now = DateTime.now().toUtc();
      int batteryLevel =
          100; // Safe default for simulators and aggressive background iOS policies
      try {
        final battery = Battery();
        batteryLevel = await battery.batteryLevel;
      } catch (e) {
        debugPrint(
          'Battery info not available over isolate, using default: $e',
        );
      }
      final outcome = await DoseLoggingService.logTaken(
        med: med,
        familyId: familyId,
        doseScheduledAt: doseScheduledAt,
      );

      if (!outcome.didLog) {
        final message = DoseLoggingService.messageForBlocked(outcome);
        if (message != null && context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
        return;
      }

      final doseLabel = DateFormat(
        'd MMM yyyy, h:mm a',
      ).format(outcome.scheduledAt.toLocal());
      final loggedLabel = DateFormat(
        'd MMM yyyy, h:mm a',
      ).format(DateTime.now());
      final dosageSuffix = med.dosage.isEmpty ? '' : ' (${med.dosage})';

      await logWellEvent(Supabase.instance.client, {
        'family_id': profile.familyId,
        'user_id': profile.userId,
        'user_name': profile.fullName,
        'event_type': 'medication_logged',
        'title': 'Dose Logged',
        'description':
            '${profile.fullName ?? 'Someone'} logged ${med.medicationName}$dosageSuffix · Dose: $doseLabel · Logged: $loggedLabel',
        'battery_level': batteryLevel,
      });

      // IMPORTANT
      ref.invalidate(allDoseLogsProvider);
      ref.invalidate(familyMedicationsProvider);
      await DoseNotificationService.instance.cancelMedication(med.id);
      //await DoseLiveActivityService.instance.end(med.id);
      await DoseLiveActivityService.instance.reschedule(med, takenToday: true);
      try {
        final meds = await ref.read(familyMedicationsProvider.future);
        await _syncDoseReminders(meds, profile.userId);
      } catch (e) {
        debugPrint('[DoseSync] resync after log failed: $e');
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✓ ${med.medicationName} dose logged!'),
            backgroundColor: ShieldColors.safeZoneGreen,
          ),
        );
      }

      // Send push
      final members = await Supabase.instance.client
          .from('family_members')
          .select('user_id, role')
          .eq('family_id', profile.familyId);

      for (final m in members) {
        final targetUserId = m['user_id'];
        final role = (m['role'] as String?)?.toLowerCase().trim() ?? '';
        if (targetUserId == profile.userId) continue;
        // Medication notifications only go to the leader and co-monitor.
        if (role != 'leader' && role != 'monitor') continue;

        try {
          await Supabase.instance.client.functions.invoke(
            'push-router',
            body: {
              "target_user_id": targetUserId,
              "title": "Dose Logged",
              "body":
                  "${profile.fullName ?? 'Someone'} logged ${med.medicationName}$dosageSuffix\nDose: $doseLabel\nLogged: $loggedLabel",
              "action": "log_dose",
            },
          );
        } catch (e) {
          debugPrint("Push failed: $e");
        }
      }
    } catch (e) {
      debugPrint('[Medication] Error logging dose: $e');

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error logging dose'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {}
  }

  Future<void> _syncChain = Future.value();

  // Future<void> _syncDoseReminders(List meds, String userId) async {
  //   final mine = meds
  //       .where((m) => m.isActive && m.assignedTo == userId)
  //       .toList();
  //   await DoseNotificationService.instance.syncMine(
  //     mine,
  //   ); // Android countdown + iOS T-15 alert
  //   await DoseLiveActivityService.instance.sync(mine); // iOS Live Activity
  // }
  Future<void> _syncDoseReminders(List meds, String userId) {
    final mine = meds
        .where((m) => m.isActive && m.assignedTo == userId)
        .toList();
    _syncChain = _syncChain.then((_) async {
      try {
        await DoseNotificationService.instance.syncMine(mine);
        await DoseLiveActivityService.instance.sync(mine);
      } catch (e) {
        debugPrint('[DoseSync] failed: $e');
      }
    });
    return _syncChain;
  }

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(currentUserProfileProvider);
    final profile = profileAsync.value;

    if (profile == null) return const SizedBox.shrink();

    final medicationsAsync = ref.watch(familyMedicationsProvider);
    return medicationsAsync.when(
      data: (meds) {
        // Find medications assigned to ME that are active
        final myMeds = meds
            .where(
              (m) =>
                  m.isActive &&
                  m.assignedTo == profile.userId &&
                  m.scheduleTimes.isNotEmpty,
            )
            .toList();

        if (myMeds.isEmpty) return const SizedBox.shrink();

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: myMeds.map((med) {
            return _ActionItemConsumer(
              med: med,
              userId: profile.userId,
              familyId: profile.familyId,
              onNotTaken: (reason, doseTime) => _logNotTaken(
                context,
                ref,
                med,
                reason,
                doseScheduledAt: doseTime,
              ),
              onLogDose: (doseTime) => _logDose(
                context,
                ref,
                med,
                profile.userId,
                profile.familyId,
                doseScheduledAt: doseTime,
              ),
            );
          }).toList(),
        );
      },
      loading: () => const SizedBox.shrink(),
      error: (_, __) => const SizedBox.shrink(),
    );
  }
}

// class _ActionItemConsumer extends ConsumerWidget {
//   final Medication med;
//   final String userId;
//   final String familyId;
//   final VoidCallback onLogDose;
//
//   const _ActionItemConsumer({
//     required this.med,
//     required this.userId,
//     required this.familyId,
//     required this.onLogDose,
//   });
//
//   @override
//   Widget build(BuildContext context, WidgetRef ref) {
//     final doseLogsAsync = ref.watch(doseLogsProvider(med.id));
//     final nextDose = med.nextDoseToday;
//     ref.invalidate(doseLogsProvider);
//
//     // We only want to show the prompt if they are scheduled today
//     if (nextDose == null) return const SizedBox.shrink();
//
//     return doseLogsAsync.when(
//       data: (logs) {
//         final now = DateTime.now();
//         // final isTakenToday = logs.any(
//         //   (log) =>
//         //       log.status == 'taken' &&
//         //       log.takenAt != null &&
//         //       log.takenAt!.year == now.year &&
//         //       log.takenAt!.month == now.month &&
//         //       log.takenAt!.day == now.day,
//         // );
//         final medicationLogs = logs
//             .where((log) => log.medicationId == med.id)
//             .toList();
//
//         medicationLogs.sort((a, b) => b.scheduledAt!.compareTo(a.scheduledAt!));
//
//         final latestLog = medicationLogs.isNotEmpty
//             ? medicationLogs.first
//             : null;
//
//         final isTakenToday = latestLog?.status == 'taken';
//         final isMissed = latestLog?.status == 'missed';
//         // print(isMissed);
//         // print("isMissed");
//         // print("isMissed");
//         if (isTakenToday) return const SizedBox.shrink(); // Already taken!
//
//         final diff = nextDose.difference(now).inMinutes;
//         // Prompt them if overdue or if due within the next hour
//         if (diff > 60) return const SizedBox.shrink();
//
//         final isOverdue = diff < 0;
//
//         return Container(
//           margin: const EdgeInsets.only(bottom: 16),
//           padding: const EdgeInsets.all(16),
//           decoration: BoxDecoration(
//             color: isOverdue
//                 ? ShieldColors.alertRed.withValues(alpha: 0.1)
//                 : Colors.amber.shade50,
//             border: Border.all(
//               color: isOverdue ? ShieldColors.alertRed : Colors.amber,
//               width: 1.5,
//             ),
//             borderRadius: ShieldDesign.roundedTwelve,
//           ),
//           child: Column(
//             crossAxisAlignment: CrossAxisAlignment.start,
//             children: [
//               Row(
//                 children: [
//                   Icon(
//                     Icons.warning_amber_rounded,
//                     color: isOverdue
//                         ? ShieldColors.alertRed
//                         : Colors.amber.shade700,
//                   ),
//                   const SizedBox(width: 8),
//                   Text(
//                     'ACTION REQUIRED',
//                     style: TextStyle(
//                       color: isOverdue
//                           ? ShieldColors.alertRed
//                           : Colors.amber.shade800,
//                       fontWeight: FontWeight.bold,
//                       fontSize: 12,
//                       letterSpacing: 1.2,
//                     ),
//                   ),
//                 ],
//               ),
//               const SizedBox(height: 12),
//               Text(
//                 'Time to take ${med.medicationName}',
//                 style: const TextStyle(
//                   fontWeight: FontWeight.bold,
//                   fontSize: 16,
//                   color: ShieldColors.textBody,
//                 ),
//               ),
//               Text(
//                 '${med.dosage} · Scheduled for ${DateFormat.jm().format(nextDose)}',
//                 style: const TextStyle(color: Colors.black87),
//               ),
//               if (med.instructions?.isNotEmpty == true)
//                 Padding(
//                   padding: const EdgeInsets.only(top: 4.0),
//                   child: Text(
//                     med.instructions!,
//                     style: const TextStyle(
//                       fontStyle: FontStyle.italic,
//                       color: Colors.black54,
//                     ),
//                   ),
//                 ),
//               const SizedBox(height: 16),
//               SizedBox(
//                 width: double.infinity,
//                 child: ElevatedButton.icon(
//                   onPressed: onLogDose,
//                   style: ElevatedButton.styleFrom(
//                     backgroundColor: ShieldColors.activeTeal,
//                     foregroundColor: Colors.white,
//                     shape: RoundedRectangleBorder(
//                       borderRadius: ShieldDesign.roundedTwelve,
//                     ),
//                     padding: const EdgeInsets.symmetric(vertical: 12),
//                   ),
//                   icon: const Icon(Icons.check_circle, size: 20),
//                   label: const Text(
//                     'I Took This',
//                     style: TextStyle(fontWeight: FontWeight.bold),
//                   ),
//                 ),
//               ),
//             ],
//           ),
//         );
//       },
//       loading: () => const SizedBox.shrink(),
//       error: (_, __) => const SizedBox.shrink(),
//     );
//   }
// }

class _ActionItemConsumer extends ConsumerStatefulWidget {
  final Medication med;
  final String userId;
  final String familyId;
  final Future<void> Function(DateTime doseTime) onLogDose;
  final Future<void> Function(String reason, DateTime doseTime) onNotTaken;

  const _ActionItemConsumer({
    super.key,
    required this.med,
    required this.userId,
    required this.familyId,
    required this.onLogDose,
    required this.onNotTaken,
  });

  @override
  ConsumerState<_ActionItemConsumer> createState() =>
      _ActionItemConsumerState();
}

class _ActionItemConsumerState extends ConsumerState<_ActionItemConsumer> {
  bool _isLogging = false;
  bool _isSkipping = false;

  Future<void> _handleNotTaken(DateTime doseTime) async {
    if (_isLogging || _isSkipping) return;

    final reason = await _askReason(context);
    if (reason == null || !mounted) return;

    setState(() => _isSkipping = true);
    try {
      await widget.onNotTaken(reason, doseTime);
    } finally {
      if (mounted) setState(() => _isSkipping = false);
    }
  }

  Future<void> _handleLogDose(DateTime doseTime) async {
    if (_isLogging) return;

    setState(() => _isLogging = true);

    try {
      await widget.onLogDose(doseTime);
    } finally {
      if (mounted) {
        setState(() => _isLogging = false);
      }
    }
  }

  /// "yesterday" / "on Nov 27" / "today" for a missed dose.
  String _missedDayLabel(DateTime doseLocal, DateTime now) {
    final days = DateTime(now.year, now.month, now.day)
        .difference(DateTime(doseLocal.year, doseLocal.month, doseLocal.day))
        .inDays;
    if (days <= 0) return 'today';
    if (days == 1) return 'yesterday';
    return 'on ${DateFormat.MMMd().format(doseLocal)}';
  }

  String _missedHeader(DateTime doseLocal, DateTime now) {
    final days = DateTime(now.year, now.month, now.day)
        .difference(DateTime(doseLocal.year, doseLocal.month, doseLocal.day))
        .inDays;
    return days <= 0 ? 'MISSED MEDICATION' : 'MISSED DOSE';
  }

  /// Time only for today's dose, date and time for an older one.
  String _doseSlotLabel(DateTime doseLocal, DateTime now) {
    final sameDay =
        doseLocal.year == now.year &&
        doseLocal.month == now.month &&
        doseLocal.day == now.day;
    return sameDay
        ? DateFormat.jm().format(doseLocal)
        : DateFormat.MMMd().add_jm().format(doseLocal);
  }

  @override
  Widget build(BuildContext context) {
    final med = widget.med;
    final userId = widget.userId;
    final familyId = widget.familyId;
    final doseLogsAsync = ref.watch(doseLogsProvider(med.id));

    // Do not invalidate providers inside build().
    return doseLogsAsync.when(
      data: (logs) {
        final now = DateTime.now();
        final startDate = med.startDate ?? now;

        bool isSameDay(DateTime? date) {
          return date != null &&
              date.year == now.year &&
              date.month == now.month &&
              date.day == now.day;
        }

        final medicationLogs = logs
            .where((log) => log.medicationId == med.id)
            .toList();

        // Check whether a dose was missed today.
        // final missedToday = medicationLogs
        //     .where(
        //       (log) => log.status == 'missed' && isSameDay(log.scheduledAt),
        //     )
        //     .toList();
        //
        // missedToday.sort((a, b) {
        //   final aTime = a.scheduledAt;
        //   final bTime = b.scheduledAt;
        //
        //   if (aTime == null) return 1;
        //   if (bTime == null) return -1;
        //
        //   return bTime.compareTo(aTime);
        // });
        // A missed dose stays actionable until that same slot is answered with
        // a 'taken' or 'not_taken' row. Taking a *later* dose does not resolve
        // it, so a dose missed yesterday still offers Log / Skip when the app
        // is opened the next day.
        final answeredSlots = medicationLogs
            .where(
              (l) =>
                  (l.status == 'taken' || l.status == 'not_taken') &&
                  l.scheduledAt != null,
            )
            .map((l) => l.scheduledAt!)
            .toList();

        // Match a taken / not_taken log to its own slot only. Half the shortest
        // gap between doses keeps a neighbouring slot from being treated as the
        // answer (same rule as the reminder cron).
        final slotTolerance = DoseSchedule.slotTolerance(med.scheduleTimes);
        // Old enough misses are left in history instead of nagging forever.
        final oldestUnresolved = now.subtract(const Duration(hours: 24));
        //
        final missedDoses = medicationLogs.where((l) {
          if (l.status != 'missed' || l.scheduledAt == null) return false;
          final due = l.scheduledAt!;
          if (due.isBefore(oldestUnresolved)) return false;
          return !answeredSlots.any(
            (slot) => slot.difference(due).abs() <= slotTolerance,
          );
        }).toList()..sort((a, b) => b.scheduledAt!.compareTo(a.scheduledAt!));

        final isMissedToday = missedDoses.isNotEmpty;
        // final takenAfter = medicationLogs
        //     .where((l) => l.status == 'taken' && l.takenAt != null)
        //     .toList();
        //
        // final isMissedToday = missedToday.isNotEmpty;

        // Match the recurrence-based taken check.
        final takenLogs = medicationLogs.where(
          (log) => log.status == 'taken' && log.takenAt != null,
        );

        bool isTakenToday = false;

        switch (med.recurrence) {
          case 'daily':
            isTakenToday = takenLogs.any((log) => isSameDay(log.takenAt));
            break;

          case 'every_other_day':
            final today = DateTime(now.year, now.month, now.day);
            final start = DateTime(
              startDate.year,
              startDate.month,
              startDate.day,
            );

            final diffDays = today.difference(start).inDays;
            final shouldTakeToday = diffDays >= 0 && diffDays % 2 == 0;

            isTakenToday =
                shouldTakeToday &&
                takenLogs.any((log) => isSameDay(log.takenAt));
            break;

          case 'weekly':
            isTakenToday = takenLogs.any((log) => isSameDay(log.takenAt));
            break;

          case 'monthly':
            isTakenToday = takenLogs.any((log) => isSameDay(log.takenAt));
            break;

          default:
            isTakenToday = takenLogs.any((log) => isSameDay(log.takenAt));
        }

        // // A taken dose hides today's reminder.
        // if (isTakenToday) {
        //   return const SizedBox.shrink();
        // }
        //
        // // Get the next scheduled dose.
        // final nextDose = med.nextDoseToday;
        //
        // // Keep today's missed dose visible, even when the next
        // // regular daily dose is tomorrow.
        // if (nextDose == null && !isMissedToday) {
        //   return const SizedBox.shrink();
        // }
        //
        // final DateTime displayDoseTime = isMissedToday
        //     ? missedToday.first.scheduledAt!
        //     : nextDose!;
        //
        // final diff = displayDoseTime.difference(now).inMinutes;
        //
        // // Show missed doses regardless of the next scheduled dose.
        // // Otherwise, show overdue doses or doses due within 24 hours.
        // if (!isMissedToday && diff > 1440) {
        //   return const SizedBox.shrink();
        // }
        //
        // final isOverdue = isMissedToday || diff < 0;
        // if (isTakenToday) {
        //   return const SizedBox.shrink();
        // }
        // The earliest dose today that has not been taken or skipped yet.
        // Null means every dose scheduled for today is done, so the card stays
        // hidden until the next scheduled dose.
        final pendingToday = med.nextUnloggedDoseForDate(now, medicationLogs);

        // Oldest missed dose that was never answered, from any recent day.
        final DateTime? earliestMissed = isMissedToday
            ? missedDoses.last.scheduledAt
            : null;

        if (pendingToday == null && earliestMissed == null) {
          return const SizedBox.shrink();
        }

        final DateTime displayDoseTime =
            earliestMissed != null &&
                (pendingToday == null || earliestMissed.isBefore(pendingToday))
            ? earliestMissed
            : pendingToday!;

        final isMissedDose =
            earliestMissed != null && !earliestMissed.isAfter(displayDoseTime);

        final diff = displayDoseTime.difference(now).inMinutes;

        // Show missed doses regardless of the next scheduled dose. Otherwise
        // show only an overdue dose or one due within the next hour.
        if (!isMissedDose && diff > 60) {
          return const SizedBox.shrink();
        }

        final isOverdue = isMissedDose || diff <= 0;
        return Container(
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: isOverdue
                ? ShieldColors.alertRed.withValues(alpha: 0.1)
                : Colors.amber.shade50,
            border: Border.all(
              color: isOverdue ? ShieldColors.alertRed : Colors.amber,
              width: 1.5,
            ),
            borderRadius: ShieldDesign.roundedTwelve,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.warning_amber_rounded,
                    color: isOverdue
                        ? ShieldColors.alertRed
                        : Colors.amber.shade700,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    isMissedDose
                        ? _missedHeader(displayDoseTime.toLocal(), now)
                        : 'ACTION REQUIRED',
                    style: TextStyle(
                      color: isOverdue
                          ? ShieldColors.alertRed
                          : Colors.amber.shade800,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                      letterSpacing: 1.2,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                isMissedDose
                    ? 'You missed ${med.medicationName} '
                          '${_missedDayLabel(displayDoseTime.toLocal(), now)}'
                    : 'Time to take ${med.medicationName}',
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                  color: ShieldColors.textBody,
                ),
              ),
              Text(
                '${med.dosage} · Scheduled for '
                '${_doseSlotLabel(displayDoseTime.toLocal(), now)}',
                style: const TextStyle(color: Colors.black87),
              ),
              if (med.instructions?.isNotEmpty == true)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    med.instructions!,
                    style: const TextStyle(
                      fontStyle: FontStyle.italic,
                      color: Colors.black54,
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  // onPressed: _isLogging ? null : _handleLogDose,
                  onPressed: (_isLogging || _isSkipping)
                      ? null
                      : () => _handleLogDose(displayDoseTime),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: ShieldColors.activeTeal,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: ShieldColors.activeTeal.withValues(
                      alpha: 0.7,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: ShieldDesign.roundedTwelve,
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: _isLogging
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              Colors.white,
                            ),
                          ),
                        )
                      : const Icon(Icons.check_circle, size: 20),
                  label: Text(
                    _isLogging ? 'Logging...' : 'I Took This',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: (_isLogging || _isSkipping)
                      ? null
                      : () => _handleNotTaken(displayDoseTime),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: ShieldColors.alertRed,
                    side: const BorderSide(color: ShieldColors.alertRed),
                    shape: RoundedRectangleBorder(
                      borderRadius: ShieldDesign.roundedTwelve,
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: _isSkipping
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cancel_outlined, size: 20),
                  label: Text(
                    _isSkipping ? 'Saving...' : 'Skip',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ],
          ),
        );
      },
      loading: () => const SizedBox.shrink(),
      error: (_, __) => const SizedBox.shrink(),
    );
  }
}
