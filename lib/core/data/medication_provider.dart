import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';

part 'medication_provider.g.dart';

class Medication {
  final String id;
  final String assignedTo;
  final String assignedName;
  final String medicationName;
  final String dosage;
  final String frequency;
  final String? instructions;
  final String? doctor;
  final List<String> scheduleTimes; // ["08:00","20:00"]
  final DateTime? startDate;
  final DateTime? endDate;
  final String recurrence; // daily, every_other_day, weekly, monthly, as_needed
  final List<int> daysOfWeek; // 0=Sun..6=Sat (for weekly)
  final bool isActive;
  final DateTime? scheduledAt;

  /// How often a missed dose keeps alerting the person taking it.
  ///
  /// - `continuous`: keep nagging on the normal fast cadence (current behaviour)
  /// - `intermittent`: only every 30 minutes
  ///
  /// Chosen by the family leader on the medication form.
  final String reminderMode;

  Medication({
    required this.id,
    required this.assignedTo,
    required this.assignedName,
    required this.medicationName,
    required this.dosage,
    required this.frequency,
    this.instructions,
    this.doctor,
    this.scheduleTimes = const [],
    this.startDate,
    this.endDate,
    this.recurrence = 'daily',
    this.daysOfWeek = const [],
    this.isActive = true,
    this.scheduledAt,
    this.reminderMode = 'continuous',
  });

  factory Medication.fromJson(Map<String, dynamic> json) {
    return Medication(
      id: (json['id'] ?? '').toString(),
      assignedTo: (json['assigned_to'] ?? '').toString(),
      assignedName: (json['assigned_name'] ?? '').toString(),
      medicationName: (json['medication_name'] ?? '').toString(),
      dosage: (json['dosage'] ?? '').toString(),
      frequency: json['frequency'] as String? ?? 'Daily',
      instructions: json['instructions'] as String?,
      doctor: json['doctor'] as String?,
      scheduleTimes: _parseStringList(json['schedule_times']),
      startDate: json['start_date'] != null
          ? DateTime.tryParse(json['start_date'].toString())
          : null,
      endDate: json['end_date'] != null
          ? DateTime.tryParse(json['end_date'].toString())
          : null,
      recurrence: json['recurrence'] as String? ?? 'daily',
      daysOfWeek: _parseIntList(json['days_of_week']),
      isActive: json['is_active'] as bool? ?? true,
      scheduledAt: json['scheduled_at'] != null
          ? DateTime.tryParse(json['scheduled_at'].toString())
          : null,
      reminderMode: (json['reminder_mode'] ?? 'continuous').toString(),
    );
  }

  static List<String> _parseStringList(dynamic val) {
    if (val == null) return [];
    if (val is List) return val.map((e) => e.toString()).toList();
    return [];
  }

  static List<int> _parseIntList(dynamic val) {
    if (val == null) return [];
    if (val is List) return val.map((e) => (e as num).toInt()).toList();
    return [];
  }

  /// Parses and sorts [scheduleTimes] ("HH:mm") into local [DateTime]s for
  /// [date], ignoring the recurrence. Used internally by the schedule helpers.
  List<DateTime> _doseTimesForDate(DateTime date) {
    final doses = <DateTime>[];
    for (final t in scheduleTimes) {
      final parts = t.split(':');
      if (parts.length != 2) continue;
      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);
      if (hour == null || minute == null) continue;
      doses.add(DateTime(date.year, date.month, date.day, hour, minute));
    }
    doses.sort((a, b) => a.compareTo(b));
    return doses;
  }

  /// True when this medication only repeats a missed reminder every 30 minutes
  /// instead of nagging continuously.
  bool get isIntermittentReminder => reminderMode == 'intermittent';

  /// Whether this medication is due on [date] according to its recurrence,
  /// start date and end date.
  bool isScheduledOn(DateTime date) {
    final day = DateTime(date.year, date.month, date.day);

    if (startDate != null) {
      final start = DateTime(startDate!.year, startDate!.month, startDate!.day);
      if (day.isBefore(start)) return false;
    }

    if (endDate != null) {
      final end = DateTime(endDate!.year, endDate!.month, endDate!.day);
      if (day.isAfter(end)) return false;
    }

    switch (recurrence) {
      case 'daily':
        return true;
      case 'every_other_day':
        if (startDate == null) return true;
        final start = DateTime(
          startDate!.year,
          startDate!.month,
          startDate!.day,
        );
        final diff = DateTime.utc(
          day.year,
          day.month,
          day.day,
        ).difference(DateTime.utc(start.year, start.month, start.day)).inDays;
        return diff.isEven;
      case 'weekly':
        final days = daysOfWeek.isEmpty
            ? (startDate == null ? <int>[] : <int>[startDate!.weekday % 7])
            : daysOfWeek;
        if (days.isEmpty) return true;
        return days.contains(day.weekday % 7);
      case 'monthly':
        return startDate == null || day.day == startDate!.day;
      case 'as_needed':
        return false;
      default:
        return true;
    }
  }

  /// Parses and sorts [scheduleTimes] ("HH:mm") into local [DateTime]s for
  /// [date]. Returns an empty list when the medication is not due that day.
  List<DateTime> scheduledDosesForDate(DateTime date) {
    if (!isScheduledOn(date)) return [];
    return _doseTimesForDate(date);
  }

  /// Returns true if [doseTime] has already been logged as 'taken' or 'not_taken'.
  bool isDoseLogged(DateTime doseTime, List<DoseLog> logs) {
    final targetLocal = doseTime.toLocal();
    return logs.any((log) {
      if (log.medicationId != id) return false;
      if (log.status != 'taken' && log.status != 'not_taken') return false;
      final scheduled = log.scheduledAt?.toLocal();
      if (scheduled == null) return false;
      return scheduled.year == targetLocal.year &&
          scheduled.month == targetLocal.month &&
          scheduled.day == targetLocal.day &&
          scheduled.hour == targetLocal.hour &&
          scheduled.minute == targetLocal.minute;
    });
  }

  /// The earliest scheduled dose on [date] that has not been taken or
  /// skipped yet. Returns null when every dose for that day is done (or the
  /// medication is not due that day).
  DateTime? nextUnloggedDoseForDate(DateTime date, List<DoseLog> logs) {
    for (final dose in scheduledDosesForDate(date)) {
      if (!isDoseLogged(dose, logs)) return dose;
    }
    return null;
  }

  /// True when [date] has scheduled doses and all of them are logged as
  /// taken or not taken.
  bool areAllDosesLoggedForDate(DateTime date, List<DoseLog> logs) {
    final doses = scheduledDosesForDate(date);
    return doses.isNotEmpty && doses.every((dose) => isDoseLogged(dose, logs));
  }

  /// The next dose that still needs attention:
  /// - the earliest unlogged dose today (even if its time already passed), or
  /// - the first dose on the next scheduled day when today is complete.
  ///
  /// Returns null for as-needed medications or when the course has ended.
  DateTime? nextActionableDose(DateTime now, List<DoseLog> logs) {
    final pendingToday = nextUnloggedDoseForDate(now, logs);
    if (pendingToday != null) return pendingToday;

    final nextDay = _nextScheduledDayAfter(now);
    if (nextDay == null) return null;

    final doses = _doseTimesForDate(nextDay);
    return doses.isEmpty ? null : doses.first;
  }

  /// The next dose at or after [from] that is still unlogged, falling back to
  /// the first dose on the next scheduled day. Doses earlier than [from] are
  /// ignored so a dose logged without full history can never move the
  /// schedule backwards.
  DateTime? nextDoseAfterLogging(DateTime from, List<DoseLog> logs) {
    for (final dose in scheduledDosesForDate(from)) {
      if (dose.isBefore(from)) continue;
      if (!isDoseLogged(dose, logs)) return dose;
    }

    final nextDay = _nextScheduledDayAfter(from);
    if (nextDay == null) return null;

    final doses = _doseTimesForDate(nextDay);
    return doses.isEmpty ? null : doses.first;
  }

  /// The next day after [date] on which this medication is scheduled.
  DateTime? _nextScheduledDayAfter(DateTime date) {
    final day = DateTime(date.year, date.month, date.day);
    final start = startDate == null
        ? null
        : DateTime(startDate!.year, startDate!.month, startDate!.day);
    final end = endDate == null
        ? null
        : DateTime(endDate!.year, endDate!.month, endDate!.day);

    var candidate = day.add(const Duration(days: 1));
    if (start != null && candidate.isBefore(start)) candidate = start;

    for (var i = 0; i < 400; i++) {
      final check = candidate.add(Duration(days: i));
      if (end != null && check.isAfter(end)) return null;
      if (isScheduledOn(check)) return check;
    }
    return null;
  }

  /// Returns the next scheduled [DateTime] (in local time) after [currentScheduledAt].
  /// Checks remaining [scheduleTimes] on the same day before advancing by [recurrence].
  DateTime nextScheduledAfter(DateTime currentScheduledAt) {
    final currentLocal = currentScheduledAt.toLocal();
    // Remaining times today only count when today is actually a scheduled day
    // (matters for weekly schedules whose pointer sits on a skipped weekday).
    final todayDoses = isScheduledOn(currentLocal)
        ? _doseTimesForDate(currentLocal)
        : const <DateTime>[];

    for (final dose in todayDoses) {
      if (dose.isAfter(currentLocal)) {
        return dose;
      }
    }

    // No more doses today; advance to the next scheduled day at the first time.
    final nextDay = _nextScheduledDayAfter(currentLocal);
    if (nextDay != null) {
      final nextDayDoses = _doseTimesForDate(nextDay);
      if (nextDayDoses.isNotEmpty) return nextDayDoses.first;
    }

    // Fallback: keep the same wall-clock time on the following day.
    return DateTime(
      currentLocal.year,
      currentLocal.month,
      currentLocal.day + 1,
      currentLocal.hour,
      currentLocal.minute,
    );
  }

  /// Returns the next scheduled dose time for today, or null if none remaining.
  DateTime? get nextDoseToday {
    if (scheduleTimes.isEmpty) return null;
    final now = DateTime.now();
    for (final doseTime in scheduledDosesForDate(now)) {
      if (doseTime.isAfter(now)) return doseTime;
    }
    return null;
  }

  /// Human-readable schedule summary
  String get scheduleSummary {
    if (scheduleTimes.isEmpty) return frequency;
    final times = scheduleTimes.map(_formatTimeString).join(', ');
    final recurrenceLabel = _recurrenceLabel;
    return _recurrenceLabel == "As Needed"
        ? recurrenceLabel
        : '$recurrenceLabel at $times';
  }

  String get _recurrenceLabel {
    switch (recurrence) {
      case 'daily':
        return 'Daily';
      case 'every_other_day':
        return 'Every Other Day';
      case 'weekly':
        return 'Weekly';
      case 'monthly':
        return 'Monthly';
      case 'as_needed':
        return 'As Needed';
      default:
        return recurrence;
    }
  }

  static String _formatTimeString(String time) {
    final parts = time.split(':');
    if (parts.length != 2) return time;
    final hour = int.tryParse(parts[0]) ?? 0;
    final minute = int.tryParse(parts[1]) ?? 0;
    final period = hour >= 12 ? 'PM' : 'AM';
    final displayHour = hour == 0 ? 12 : (hour > 12 ? hour - 12 : hour);
    return '$displayHour:${minute.toString().padLeft(2, '0')} $period';
  }
}

class DoseLog {
  final String id;
  final String medicationId;
  final String userId;
  final String familyId;
  final DateTime? scheduledAt;
  final DateTime? takenAt;
  final String status; // pending, taken, missed, skipped
  final String? notes;
  final String? reason;

  final DateTime? acknowledgedAt;

  DoseLog({
    required this.id,
    required this.medicationId,
    required this.userId,
    required this.familyId,
    this.scheduledAt,
    this.takenAt,
    required this.status,
    this.notes,
    this.reason,
    this.acknowledgedAt,
  });

  factory DoseLog.fromJson(Map<String, dynamic> json) {
    return DoseLog(
      id: (json['id'] ?? '').toString(),
      medicationId: (json['medication_id'] ?? '').toString(),
      userId: (json['user_id'] ?? '').toString(),
      familyId: (json['family_id'] ?? '').toString(),
      scheduledAt: json['scheduled_at'] != null
          ? DateTime.tryParse(json['scheduled_at'].toString())
          : null,
      // scheduledAt: json['scheduled_at'] == null
      //     ? null
      //     : DateTime.parse(json['scheduled_at'].toString()),
      takenAt: json['taken_at'] != null
          ? DateTime.parse(json['taken_at'] as String)
          : null,
      status: (json['status'] ?? '').toString(),
      notes: json['notes'] as String?,
      reason: json['reason'] as String?,
      acknowledgedAt: json['acknowledged_at'] == null
          ? null
          : DateTime.parse(json['acknowledged_at'].toString()).toLocal(),
    );
  }
}

@riverpod
Stream<List<Medication>> familyMedications(Ref ref) async* {
  final profile = await ref.watch(currentUserProfileProvider.future);
  if (profile == null) {
    yield [];
    return;
  }

  final supabase = Supabase.instance.client;
  final stream = supabase
      .from('medications')
      .stream(primaryKey: ['id'])
      .eq('family_id', profile.familyId)
      .order('created_at', ascending: false);
  final List<Medication> lastGood = [];
  await for (final events in stream) {
    try {
      final parsed = events.map((e) => Medication.fromJson(e)).toList();
      lastGood
        ..clear()
        ..addAll(parsed);
      yield parsed;
    } catch (err) {
      debugPrint('[MedicationProvider] Parse error: $err');
      yield List<Medication>.from(lastGood);
    }
  }
}

@riverpod
Stream<List<DoseLog>> allDoseLogs(Ref ref) async* {
  final profile = await ref.watch(currentUserProfileProvider.future);
  if (profile == null) {
    yield [];
    return;
  }

  final supabase = Supabase.instance.client;
  final stream = supabase
      .from('dose_logs')
      .stream(primaryKey: ['id'])
      .eq('family_id', profile.familyId)
      .order('scheduled_at', ascending: false);
  final List<DoseLog> lastGood = [];
  await for (final events in stream) {
    try {
      final parsed = events.map((e) => DoseLog.fromJson(e)).toList();
      lastGood
        ..clear()
        ..addAll(parsed);
      yield parsed;
    } catch (err) {
      debugPrint('[DoseLogProvider] Parse error: $err');
      yield List<DoseLog>.from(lastGood);
    }
  }
}

final allDoseLogsProvider = StreamProvider<List<DoseLog>>((ref) {
  final supabase = Supabase.instance.client;

  return supabase
      .from('dose_logs')
      .stream(primaryKey: ['id'])
      .map((data) {
        try {
          return data.map((e) => DoseLog.fromJson(e)).toList();
        } catch (err) {
          debugPrint('[AllDoseLogsProvider] Parse error: $err');
          return <DoseLog>[];
        }
      });
});
final allMedicationHistoryProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((
      ref,
      familyId,
    ) async {
      final data = await Supabase.instance.client
          .from('dose_logs')
          .select('''
      scheduled_at,
      created_at,
      taken_at,
      status,
      reason,
      medications!inner(
        medication_name,
        dosage,
        family_id
      ),
      profiles!dose_logs_user_id_fkey(
        full_name,
        id
      )
    ''')
          .eq('medications.family_id', familyId)
          .order('created_at', ascending: false);

      return List<Map<String, dynamic>>.from(data);
    }); //
// @riverpod
// Stream<List<DoseLog>> doseLogs(Ref ref, String medicationId) async* {
//   final supabase = Supabase.instance.client;
//   yield* supabase
//       .from('dose_logs')
//       .stream(primaryKey: ['id'])
//       .eq('medication_id', medicationId)
//       .order('scheduled_at', ascending: false)
//       .map((events) => events.map((e) => DoseLog.fromJson(e)).toList());
// }
