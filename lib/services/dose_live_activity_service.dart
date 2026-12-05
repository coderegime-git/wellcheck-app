import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:live_activities/live_activities.dart';

class DoseLiveActivityService {
  DoseLiveActivityService._();

  static final instance = DoseLiveActivityService._();

  //static const _appGroup = 'group.com.app.wellcheck';
  static const _appGroup = 'group.com.app.wellcheck';
  final _la = LiveActivities();
  bool _ready = false;
  static const leadMinutes = 7 * 60;
  final Map<String, Timer> _timers = {};

  Future<void> _start(
    String medId,
    String name,
    String dosage,
    DateTime next,
  ) async {
    final now = DateTime.now();
    if (!next.isAfter(now)) return;
    final id = await _la.createActivity(
      'dose_$medId',
      _data(name, dosage, next),
      removeWhenAppIsKilled: false,
      staleIn: next.difference(now),
    );
    debugPrint('[LiveActivity] created=$id for $medId');
  }

  Future<bool> _prepare() async {
    if (!Platform.isIOS) return false;
    if (!_ready) {
      await _la.init(appGroupId: _appGroup);
      _ready = true;
    }
    return _la.areActivitiesEnabled();
  }

  Map<String, dynamic> _data(String name, String dosage, DateTime dose) => {
    'name': name,
    'dosage': dosage,
    'doseAtMs': dose.millisecondsSinceEpoch.toString(),
    // string avoids type issues
  };

  /// Start a countdown for every medication whose next dose is inside the window
  // Future<void> sync(List<dynamic> myMeds, {int windowMinutes = 180}) async {
  //   if (!await _prepare()) return;
  //
  //   await _la.endAllActivities();
  //
  //   final now = DateTime.now();
  //   for (final m in myMeds) {
  //     final DateTime? next = (m.nextDoseToday as DateTime?)?.toLocal();
  //     if (next == null || !next.isAfter(now)) continue;
  //     if (next.difference(now).inMinutes > windowMinutes) continue;
  //
  //     // final id = await _la.createActivity(
  //     //   'dose_${m.id}',
  //     //   _data('${m.medicationName}', '${m.dosage}', next),
  //     //   staleIn: next.difference(now),
  //     // );
  //     final local = next.toLocal();
  //     debugPrint(
  //       '[LiveActivity] next=$local now=$now diff=${local.difference(now)}',
  //     );
  //
  //     final id = await _la.createActivity(
  //       'dose_${m.id}',
  //       _data('${m.medicationName}', '${m.dosage}', local),
  //       staleIn: local.difference(now),
  //     );
  //     debugPrint('[LiveActivity] created=$id for ${m.id}');
  //   }
  // }

  //Live
  // Future<void> sync(List<dynamic> myMeds) async {
  //   if (!await _prepare()) return;
  //
  //   for (final t in _timers.values) {
  //     t.cancel();
  //   }
  //   _timers.clear();
  //   await _la.endAllActivities();
  //
  //   final now = DateTime.now();
  //   for (final m in myMeds) {
  //     final DateTime? next = (m.nextDoseToday as DateTime?)?.toLocal();
  //     if (next == null || !next.isAfter(now)) continue;
  //
  //     final medId = m.id as String;
  //     final name = '${m.medicationName}';
  //     final dosage = '${m.dosage}';
  //     final start = next.subtract(const Duration(minutes: leadMinutes));
  //
  //     if (!start.isAfter(now)) {
  //       // already inside the lead window: start now
  //       await _start(medId, name, dosage, next);
  //     } else {
  //       // start automatically at T - leadMinutes
  //       _timers[medId] = Timer(start.difference(now), () {
  //         _start(medId, name, dosage, next);
  //       });
  //     }
  //   }
  // }
  Future<void> sync(List<dynamic> myMeds) async {
    if (!await _prepare()) return;

    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    await _la.endAllActivities();

    _pruneHandled();
    for (final m in myMeds) {
      _schedule(m);
    }
  }

  /// Doses already taken / skipped, per medication, so the countdown moves on to
  /// the next scheduled time of the same day instead of the same dose again.
  final Map<String, Set<DateTime>> _handled = {};

  /// Call after taken / not taken so the countdown moves to the next occurrence
  Future<void> reschedule(
    dynamic m, {
    bool takenToday = true,
    DateTime? doseAt,
  }) async {
    final id = m.id as String;
    if (takenToday) _markHandled(m, doseAt: doseAt);
    await end(id);
    if (!await _prepare()) return;
    _schedule(m);
  }

  void _markHandled(dynamic m, {DateTime? doseAt}) {
    final dose = doseAt ?? _currentDose(m);
    if (dose == null) return;
    (_handled[m.id as String] ??= <DateTime>{})
        .add(DoseSchedule.atMinute(dose));
  }

  /// The dose being acted on: the latest one already started today, otherwise
  /// the next one still to come today.
  DateTime? _currentDose(dynamic m) {
    final now = DateTime.now();
    List<DateTime> today;
    try {
      today = List<DateTime>.from(m.scheduledDosesForDate(now) as List);
    } catch (_) {
      return null;
    }
    DateTime? latestPast;
    for (final dose in today) {
      if (dose.isAfter(now)) return latestPast ?? dose;
      latestPast = dose;
    }
    return latestPast;
  }

  void _pruneHandled() {
    final cutoff = DateTime.now().subtract(const Duration(days: 2));
    _handled.removeWhere((_, doses) {
      doses.removeWhere((d) => d.isBefore(cutoff));
      return doses.isEmpty;
    });
  }

  void _schedule(dynamic m) {
    final now = DateTime.now();
    final medId = m.id as String;
    final List<String> times = List<String>.from(m.scheduleTimes ?? <String>[]);
    if (times.isEmpty) return;

    final DateTime? next = DoseSchedule.nextDose(
      scheduleTimes: times,
      recurrence: '${m.recurrence ?? 'daily'}',
      frequency: '${m.frequency ?? ''}',
      daysOfWeek: (m.daysOfWeek as List?)?.cast<int>(),
      startDate: (m.startDate as DateTime?) ?? now,
      endDate: m.endDate as DateTime?,
      handledDoses: _handled[medId] ?? const <DateTime>{},
      now: now,
    );

    if (next == null || !next.isAfter(now)) return;

    // debugPrint('[LiveActivity] next=$next for $medId');

    final name = '${m.medicationName}';
    final dosage = '${m.dosage}';
    final start = next.subtract(const Duration(minutes: leadMinutes));

    if (!start.isAfter(now)) {
      _start(medId, name, dosage, next);
    } else {
      _timers[medId]?.cancel();
      _timers[medId] = Timer(start.difference(now), () {
        _start(medId, name, dosage, next);
      });
    }
  }

  // Future<void> end(String medId) async {
  //   if (!await _prepare()) return;
  //   await _la.endActivity('dose_$medId');
  // }
  Future<void> end(String medId) async {
    _timers.remove(medId)?.cancel();
    if (!await _prepare()) return;
    await _la.endActivity('dose_$medId');
  }

  /// Demo: countdown for a fake dose, no medication needed
  Future<void> demo({int minutes = 2}) async {
    if (!await _prepare()) return;
    final dose = DateTime.now().add(Duration(minutes: minutes));
    await _la.createActivity(
      'dose_demo',
      _data('Lexapro', '10mg', dose),
      staleIn: Duration(minutes: minutes),
    );
  }
}

class DoseSchedule {
  /// Normalises a moment to its minute, so a dose time and a dose log for the
  /// same dose compare equal regardless of seconds / time zone handling.
  static DateTime atMinute(DateTime d) =>
      DateTime(d.year, d.month, d.day, d.hour, d.minute);

  /// Next dose at or after [now] that is not in [handledDoses].
  /// daysOfWeek uses Sunday = 0 ... Saturday = 6, same as the cron.
  static DateTime? nextDose({
    required List<String> scheduleTimes,
    required String recurrence,
    required String frequency,
    required DateTime startDate,
    List<int>? daysOfWeek,
    DateTime? endDate,
    Set<DateTime> handledDoses = const {},
    DateTime? now,
  }) {
    final doses = upcomingDoses(
      scheduleTimes: scheduleTimes,
      recurrence: recurrence,
      frequency: frequency,
      startDate: startDate,
      daysOfWeek: daysOfWeek,
      endDate: endDate,
      handledDoses: handledDoses,
      now: now,
      limit: 1,
    );
    return doses.isEmpty ? null : doses.first;
  }

  /// The next [limit] doses at or after [now], earliest first.
  ///
  /// Every entry of [scheduleTimes] is its own dose, so a medication set at
  /// 09:00 and 12:00 returns both for the same date. Doses already logged
  /// (passed in [handledDoses]) are skipped, which is what makes a 09:00 dose
  /// hand over to the 12:00 one once it is taken or marked not taken.
  static List<DateTime> upcomingDoses({
    required List<String> scheduleTimes,
    required String recurrence,
    required String frequency,
    required DateTime startDate,
    List<int>? daysOfWeek,
    DateTime? endDate,
    Set<DateTime> handledDoses = const {},
    DateTime? now,
    int limit = 1,
  }) {
    final from = now ?? DateTime.now();
    final out = <DateTime>[];
    if (limit <= 0) return out;
    if (frequency.toLowerCase().contains('as needed')) return out;

    final minutes = scheduleTimes.map(_parseTime).whereType<int>().toList()
      ..sort();
    if (minutes.isEmpty) return out;

    final kind = frequency.toLowerCase().contains('weekly')
        ? 'weekly'
        : recurrence;
    final startDay = DateTime(startDate.year, startDate.month, startDate.day);
    final endDay = endDate == null
        ? null
        : DateTime(endDate.year, endDate.month, endDate.day);
    final weekDays = (daysOfWeek == null || daysOfWeek.isEmpty)
        ? <int>{startDate.weekday % 7}
        : daysOfWeek.toSet();

    for (var i = 0; out.length < limit && i < 400; i++) {
      // DateTime() normalizes overflow and is DST-safe (unlike add(Duration))
      final day = DateTime(from.year, from.month, from.day + i);
      if (day.isBefore(startDay)) continue;
      if (endDay != null && day.isAfter(endDay)) break;

      final ok = switch (kind) {
        'every_other_day' =>
          DateTime.utc(day.year, day.month, day.day)
                      .difference(
                        DateTime.utc(
                          startDay.year,
                          startDay.month,
                          startDay.day,
                        ),
                      )
                      .inDays %
                  2 ==
              0,
        'weekly' => weekDays.contains(day.weekday % 7),
        'monthly' => day.day == startDate.day,
        _ => true, // daily
      };
      if (!ok) continue;

      for (final minuteOfDay in minutes) {
        final dose = DateTime(
          day.year,
          day.month,
          day.day,
          minuteOfDay ~/ 60,
          minuteOfDay % 60,
        );
        if (dose.isBefore(from)) continue;
        if (handledDoses.contains(dose)) continue;
        out.add(dose);
        if (out.length >= limit) break;
      }
    }
    return out;
  }

  /// Half the shortest gap between two doses (capped at 15 minutes), mirroring
  /// the cron's `slotMatchMs()` so a dose-log match can never reach a
  /// neighbouring slot.
  static Duration slotTolerance(List<String> scheduleTimes) {
    const cap = Duration(minutes: 15);
    final minutes = scheduleTimes.map(_parseTime).whereType<int>().toList()
      ..sort();

    var minGap = 0;
    for (var i = 1; i < minutes.length; i++) {
      final gap = minutes[i] - minutes[i - 1];
      if (gap <= 0) continue;
      if (minGap == 0 || gap < minGap) minGap = gap;
    }

    if (minGap == 0) return cap;
    final half = Duration(milliseconds: minGap * 30000 - 1000);
    if (half.isNegative) return Duration.zero;
    return half < cap ? half : cap;
  }

  /// "08:30" -> 510 (minutes since midnight)
  static int? _parseTime(String time) {
    final parts = time.split(':');
    if (parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return h * 60 + m;
  }
}
