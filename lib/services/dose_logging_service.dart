import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/data/medication_provider.dart';
import 'dose_live_activity_service.dart';

/// Result of trying to record a dose.
enum DoseLogStatus {
  /// A dose row was written and the schedule pointer advanced.
  logged,

  /// The medication is as-needed, so only the dose row was written.
  asNeeded,

  /// This exact slot already has a taken / not_taken / skipped row.
  alreadyLogged,

  /// The dose may not be logged yet (more than an hour before its slot).
  notYetAllowed,

  /// The dose's logging window has closed.
  windowExpired,

  /// The course has ended, so there is nothing left to schedule.
  courseEnded,
}

class DoseLogOutcome {
  const DoseLogOutcome({
    required this.status,
    required this.scheduledAt,
    this.nextScheduledAt,
    this.allowedFrom,
  });

  final DoseLogStatus status;

  /// The exact slot that was acted on (UTC).
  final DateTime scheduledAt;

  /// New `medications.scheduled_at` pointer, when it was moved.
  final DateTime? nextScheduledAt;

  /// Earliest moment the dose may be logged, for [DoseLogStatus.notYetAllowed].
  final DateTime? allowedFrom;

  bool get didLog =>
      status == DoseLogStatus.logged || status == DoseLogStatus.asNeeded;
}

/// Single implementation of "record a dose and move the schedule forward".
///
/// Every screen used to carry its own copy of this logic; one of them advanced
/// `scheduled_at` by a whole day / recurrence step instead of the next
/// `schedule_times` entry, so a second dose later the same day was skipped.
///
/// Rules, matching `medication-reminder-cron`:
/// * `dose_logs.scheduled_at` is the slot the user acted on, never "now".
/// * `medications.scheduled_at` is a pointer to the next pending slot: the next
///   unlogged time on the same day, and only when the day is exhausted does the
///   recurrence advance (see [Medication.nextScheduledAfter] /
///   `nextSlotAfter` in the cron).
/// * The pointer update is conditional on it still sitting on the logged slot,
///   so a concurrent device or cron run can never double-advance it.
/// * An existing `missed` row for another slot is never rewritten; only the
///   nagging flag of rows belonging to the logged slot is cleared.
class DoseLoggingService {
  DoseLoggingService._();

  /// How far before / after a slot a dose may be logged without an explicit
  /// slot selection.
  static const loggingWindow = Duration(hours: 1);

  /// A `missed` row is created on its slot, so a small window is enough to
  /// associate it with the dose being logged.
  static const _missedMatchWindow = Duration(minutes: 2);

  /// Records a dose as taken for [doseScheduledAt] (or the dose that is
  /// currently due when no slot is passed).
  static Future<DoseLogOutcome> logTaken({
    required Medication med,
    required String familyId,
    DateTime? doseScheduledAt,
    bool enforceWindow = true,
  }) async {
    final supabase = Supabase.instance.client;
    final now = DateTime.now().toUtc();
    final stored = await _loadMedication(supabase, med);

    if (_isAsNeeded(stored)) {
      await _writeDoseRow(
        supabase,
        medication: stored,
        familyId: familyId,
        scheduledAt: doseScheduledAt?.toUtc() ?? now,
        takenAt: now,
        status: 'taken',
      );
      return DoseLogOutcome(
        status: DoseLogStatus.asNeeded,
        scheduledAt: doseScheduledAt?.toUtc() ?? now,
      );
    }

    final slot = await _resolveSlot(
      supabase,
      stored,
      explicit: doseScheduledAt,
      now: now,
    );
    if (slot == null) {
      return DoseLogOutcome(
        status: DoseLogStatus.courseEnded,
        scheduledAt: stored.scheduledAt?.toUtc() ?? now,
      );
    }

    final missed = await _openMissedIds(supabase, stored.id, slot);
    final tolerance = DoseSchedule.slotTolerance(stored.scheduleTimes);

    // A dose missed more than 24 hours ago can no longer be logged.
    if (now.difference(slot) >= const Duration(hours: 24)) {
      return DoseLogOutcome(
        status: DoseLogStatus.windowExpired,
        scheduledAt: slot,
      );
    }

    if (missed.isEmpty && enforceWindow) {
      final allowedFrom = slot.subtract(loggingWindow);
      if (now.isBefore(allowedFrom)) {
        return DoseLogOutcome(
          status: DoseLogStatus.notYetAllowed,
          scheduledAt: slot,
          allowedFrom: allowedFrom,
        );
      }
      if (doseScheduledAt == null && now.isAfter(slot.add(loggingWindow))) {
        return DoseLogOutcome(
          status: DoseLogStatus.windowExpired,
          scheduledAt: slot,
        );
      }
    }

    if (await _slotAlreadyAnswered(supabase, stored.id, slot, tolerance)) {
      return DoseLogOutcome(
        status: DoseLogStatus.alreadyLogged,
        scheduledAt: slot,
        nextScheduledAt: stored.scheduledAt?.toUtc(),
      );
    }

    await _writeDoseRow(
      supabase,
      medication: stored,
      familyId: familyId,
      scheduledAt: slot,
      takenAt: now,
      status: 'taken',
    );
    await _stopNags(supabase, missed);

    final next = await _advancePointer(supabase, stored, slot);
    return DoseLogOutcome(
      status: DoseLogStatus.logged,
      scheduledAt: slot,
      nextScheduledAt: next,
    );
  }

  /// Records a dose as not taken (skipped) for [doseScheduledAt] (or the dose
  /// that is currently due when no slot is passed).
  static Future<DoseLogOutcome> logNotTaken({
    required Medication med,
    required String familyId,
    required String reason,
    DateTime? doseScheduledAt,
  }) async {
    final supabase = Supabase.instance.client;
    final now = DateTime.now().toUtc();
    final stored = await _loadMedication(supabase, med);
    final asNeeded = _isAsNeeded(stored);

    final slot =
        doseScheduledAt?.toUtc() ??
        (asNeeded ? now : (stored.scheduledAt?.toUtc() ?? now));

    // A dose missed more than 24 hours ago can no longer be logged.
    if (!asNeeded && now.difference(slot) >= const Duration(hours: 24)) {
      return DoseLogOutcome(
        status: DoseLogStatus.windowExpired,
        scheduledAt: slot,
      );
    }

    // The cron may already have created a missed row for this exact slot;
    // converting it keeps one row per dose instead of adding a duplicate.
    final converted = await supabase
        .from('dose_logs')
        .update({'status': 'not_taken', 'reason': reason, 'nag_active': false})
        .eq('medication_id', stored.id)
        .eq('user_id', stored.assignedTo)
        .eq('status', 'missed')
        .eq('nag_active', true)
        .gte(
          'scheduled_at',
          slot.subtract(_missedMatchWindow).toIso8601String(),
        )
        .lte('scheduled_at', slot.add(_missedMatchWindow).toIso8601String())
        .select('id');

    if (converted.isNotEmpty) {
      return DoseLogOutcome(
        status: asNeeded ? DoseLogStatus.asNeeded : DoseLogStatus.logged,
        scheduledAt: slot,
        nextScheduledAt: stored.scheduledAt?.toUtc(),
      );
    }

    await _writeDoseRow(
      supabase,
      medication: stored,
      familyId: familyId,
      scheduledAt: slot,
      status: 'not_taken',
      reason: reason,
    );

    final next = asNeeded
        ? null
        : await _advancePointer(supabase, stored, slot);
    return DoseLogOutcome(
      status: asNeeded ? DoseLogStatus.asNeeded : DoseLogStatus.logged,
      scheduledAt: slot,
      nextScheduledAt: next,
    );
  }

  /// Next `medications.scheduled_at` pointer after [loggedSlot], or null when
  /// the course has ended.
  ///
  /// Mirrors the cron's `nextSlotAfter`: every `schedule_times` entry later on
  /// the same day wins over advancing the day, and `start_date` / `end_date` /
  /// `days_of_week` are honoured by [Medication.nextScheduledAfter].
  static DateTime? nextPointerAfter(Medication med, DateTime loggedSlot) {
    final next = med.nextScheduledAfter(loggedSlot.toLocal());

    final end = med.endDate;
    if (end != null) {
      final lastDay = DateTime(end.year, end.month, end.day, 23, 59, 59);
      if (next.isAfter(lastDay) || !med.isScheduledOn(next)) return null;
    }

    return next;
  }

  /// User-facing message for an outcome that did not record a dose.
  static String? messageForBlocked(DoseLogOutcome outcome) {
    switch (outcome.status) {
      case DoseLogStatus.notYetAllowed:
        final from = outcome.allowedFrom ?? outcome.scheduledAt;
        final difference = from.difference(DateTime.now().toUtc());
        final hours = difference.inHours;
        final minutes = difference.inMinutes % 60;
        final seconds = difference.inSeconds % 60;
        if (hours > 0) {
          return 'Medication can be logged in ${hours}h ${minutes}m ${seconds}s.';
        }
        if (minutes > 0) {
          return 'Medication can be logged in ${minutes}m ${seconds}s.';
        }
        return 'Medication can be logged in ${seconds}s.';
      case DoseLogStatus.windowExpired:
        return 'The medication logging window has expired.';
      case DoseLogStatus.alreadyLogged:
        return 'Medication already recorded.';
      case DoseLogStatus.logged:
      case DoseLogStatus.asNeeded:
      case DoseLogStatus.courseEnded:
        return null;
    }
  }

  /// Whether the medication has no slot to move: as-needed meds, or a med
  /// whose schedule pointer was never set.
  static bool _isAsNeeded(Medication med) =>
      med.recurrence == 'as_needed' || med.scheduledAt == null;

  /// The slot being acted on: the explicit dose, else the dose that is due now.
  ///
  /// "Due now" is the latest unlogged dose of the day that has already started,
  /// falling back to the next unlogged dose today and finally to the stored
  /// pointer. This is what lets a 09:00 dose hand over to the 12:00 one.
  static Future<DateTime?> _resolveSlot(
    SupabaseClient supabase,
    Medication stored, {
    required DateTime? explicit,
    required DateTime now,
  }) async {
    if (explicit != null) return explicit.toUtc();

    final localNow = now.toLocal();
    final logs = await _logsForDay(supabase, stored.id, localNow);
    final todaysDoses = stored.scheduledDosesForDate(localNow);
    final unlogged = todaysDoses
        .where((dose) => !stored.isDoseLogged(dose, logs))
        .toList();

    if (unlogged.isEmpty) {
      final pointer = stored.scheduledAt?.toUtc();
      // A legacy row without schedule_times has nothing else to compare with.
      if (pointer == null || stored.scheduleTimes.isEmpty) return pointer;
      // Every dose today is already answered. The pointer now targets another
      // day, and logging it here would record a future dose as taken today.
      final localPointer = pointer.toLocal();
      final sameDay =
          localPointer.year == localNow.year &&
          localPointer.month == localNow.month &&
          localPointer.day == localNow.day;
      return sameDay ? pointer : null;
    }

    final started = unlogged.where((dose) => !dose.isAfter(localNow)).toList();
    return (started.isNotEmpty ? started.last : unlogged.first).toUtc();
  }

  static Future<List<DoseLog>> _logsForDay(
    SupabaseClient supabase,
    String medicationId,
    DateTime localDay,
  ) async {
    final start = DateTime(localDay.year, localDay.month, localDay.day);
    final end = start.add(const Duration(days: 1));
    final rows = await supabase
        .from('dose_logs')
        .select('*')
        .eq('medication_id', medicationId)
        .gte('scheduled_at', start.toUtc().toIso8601String())
        .lt('scheduled_at', end.toUtc().toIso8601String());

    return rows
        .map((row) => DoseLog.fromJson(Map<String, dynamic>.from(row)))
        .toList();
  }

  /// Unresolved `missed` rows that belong to [slot].
  static Future<List<String>> _openMissedIds(
    SupabaseClient supabase,
    String medicationId,
    DateTime slot,
  ) async {
    final rows = await supabase
        .from('dose_logs')
        .select('id')
        .eq('medication_id', medicationId)
        .eq('status', 'missed')
        .eq('nag_active', true)
        .isFilter('taken_at', null)
        .gte(
          'scheduled_at',
          slot.subtract(_missedMatchWindow).toIso8601String(),
        )
        .lte('scheduled_at', slot.add(_missedMatchWindow).toIso8601String());

    return rows.map((row) => '${row['id']}').toList();
  }

  /// Whether [slot] already has a taken / not_taken / skipped row.
  static Future<bool> _slotAlreadyAnswered(
    SupabaseClient supabase,
    String medicationId,
    DateTime slot,
    Duration tolerance,
  ) async {
    final rows = await supabase
        .from('dose_logs')
        .select('id, scheduled_at')
        .eq('medication_id', medicationId)
        .inFilter('status', const ['taken', 'not_taken', 'skipped'])
        .gte('scheduled_at', slot.subtract(tolerance).toIso8601String())
        .lte('scheduled_at', slot.add(tolerance).toIso8601String());

    for (final row in rows) {
      final logged = DateTime.tryParse('${row['scheduled_at']}')?.toUtc();
      if (logged == null) continue;
      if (logged.difference(slot).abs() <= tolerance) return true;
    }
    return false;
  }

  static Future<void> _writeDoseRow(
    SupabaseClient supabase, {
    required Medication medication,
    required String familyId,
    required DateTime scheduledAt,
    required String status,
    DateTime? takenAt,
    String? reason,
  }) async {
    // The unique index on (medication_id, scheduled_at, status) makes this
    // idempotent, so a retry or a second device cannot create a duplicate.
    await supabase
        .from('dose_logs')
        .upsert(
          {
            'medication_id': medication.id,
            'user_id': medication.assignedTo,
            'family_id': familyId,
            'scheduled_at': scheduledAt.toIso8601String(),
            if (takenAt != null) 'taken_at': takenAt.toIso8601String(),
            'status': status,
            if (reason != null) 'reason': reason,
          },
          onConflict: 'medication_id,scheduled_at,status',
          ignoreDuplicates: true,
        );
  }

  static Future<void> _stopNags(
    SupabaseClient supabase,
    List<String> missedIds,
  ) async {
    if (missedIds.isEmpty) return;
    await supabase
        .from('dose_logs')
        .update({'nag_active': false})
        .inFilter('id', missedIds)
        .select('id');
  }

  /// Moves `medications.scheduled_at` to the slot after [slot].
  ///
  /// The update is conditional on the pointer still being [slot]; when the cron
  /// or another device already moved it the write is a no-op, so the pointer is
  /// never advanced twice for one dose.
  static Future<DateTime?> _advancePointer(
    SupabaseClient supabase,
    Medication stored,
    DateTime slot,
  ) async {
    final next = nextPointerAfter(stored, slot);
    final pointer = stored.scheduledAt?.toUtc();
    final pointerIso = pointer?.toIso8601String();

    if (next == null) {
      if (pointerIso == null) return null;
      // Mirror the cron: deactivate a finished course instead of scheduling a
      // dose past `end_date`.
      await supabase
          .from('medications')
          .update({'is_active': false, 'reminder_sent': true})
          .eq('id', stored.id)
          .eq('scheduled_at', pointerIso)
          .select('id');
      return null;
    }

    final patch = {
      'scheduled_at': next.toUtc().toIso8601String(),
      'reminder_sent': false,
      'reminder_sent_at': null,
    };

    final moved = await supabase
        .from('medications')
        .update(patch)
        .eq('id', stored.id)
        .eq('scheduled_at', slot.toUtc().toIso8601String())
        .select('id');
    if (moved.isNotEmpty) return next;

    // The pointer was not on this slot: someone else already advanced it.
    if (pointer == null || !pointer.isBefore(next.toUtc())) return pointer;

    // Stale pointer behind the logged slot (for example a missed dose from an
    // earlier day): move it forward, still conditional on the value we read.
    await supabase
        .from('medications')
        .update(patch)
        .eq('id', stored.id)
        .eq('scheduled_at', pointerIso!)
        .select('id');
    return next;
  }

  /// Reads the current row so scheduling decisions use stored values rather
  /// than a possibly stale realtime snapshot.
  static Future<Medication> _loadMedication(
    SupabaseClient supabase,
    Medication med,
  ) async {
    try {
      final row = await supabase
          .from('medications')
          .select('*')
          .eq('id', med.id)
          .single();
      return Medication.fromJson(Map<String, dynamic>.from(row));
    } catch (error) {
      debugPrint('[DoseLogging] using cached medication: $error');
      return med;
    }
  }
}
