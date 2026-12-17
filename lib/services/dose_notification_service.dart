import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:well_check_v3/services/dose_live_activity_service.dart';

class DoseNotificationService {
  DoseNotificationService._();

  static final instance = DoseNotificationService._();

  static const _countdownMinutes = 15;
  static const _repeatInterval = 5; // minutes between pre-dose reminders
  static const _slots = 7; // how many upcoming doses to schedule
  static const _missedGraceMinutes = 5;
  static const _missedInterval = 1; // minutes between missed reminders
  static const _missedRepeats = 6; // missed reminders after the dose time
  // Intermittent mode (medications.reminder_mode = 'intermittent'): instead of
  // nagging every minute, repeat every 30 minutes, four times.
  static const _intermittentInterval = 30;
  static const _intermittentRepeats = 4;
  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;
  static const _maxPending = 60; // iOS cap is 64, leave headroom

  /// Missed reminders after the dose time depend on the medication's mode:
  /// continuous nags every minute, intermittent every 30 minutes.
  static int _missedRepeatsFor(String reminderMode) =>
      reminderMode == 'intermittent' ? _intermittentRepeats : _missedRepeats;
  static int _missedIntervalFor(String reminderMode) =>
      reminderMode == 'intermittent' ? _intermittentInterval : _missedInterval;

  // One id per (medication, dose of that day, repeat) so a 09:00 dose and a
  // 12:00 dose of the same medication never overwrite each other.
  int _repeatId(String medId, int doseIndex, int r) =>
      10000000 + (medId.hashCode.abs() % 10000) * 1000 + doseIndex * 100 + r;
  static const _actionLog = 'dose_log';
  static const _actionSkip = 'dose_skip';
  static const _iosCategory = 'dose_actions';

  /// Set this from your app (see step 5)
  Future<void> Function(String medId, String action)? onAction;
  (String, String)? _pendingAction;

  // Future<void> syncMine(List<dynamic> myMeds) async {
  //   await init();
  //   await _plugin
  //       .cancelAll(); // or cancelMedication(id) per med if you have other notifications
  //   final now = DateTime.now();
  //   final mode = await _scheduleMode();
  //
  //   final doses = <({String id, String name, String dosage, DateTime at})>[];
  //   for (final m in myMeds) {
  //     final DateTime? next = m.nextDoseToday;
  //     if (next == null || !next.isAfter(now)) continue;
  //     doses.add((
  //       id: m.id as String,
  //       name: m.medicationName as String,
  //       dosage: '${m.dosage}',
  //       at: next.toLocal(),
  //     ));
  //   }
  //   doses.sort((a, b) => a.at.compareTo(b.at));
  //
  //   // // 2 notifications per dose
  //   // for (final d in doses.take(_maxPending ~/ (1 + _missedRepeats))) {
  //   //   await _scheduleDose(
  //   //     medId: d.id,
  //   //     name: d.name,
  //   //     dosage: d.dosage,
  //   //     dose: d.at,
  //   //     slot: 0,
  //   //     mode: mode,
  //   //   );
  //   // }
  //   for (final d in doses.take(
  //     _maxPending ~/ (1 + _missedRepeats + _countdownMinutes),
  //   )) {
  //     await _scheduleDose(
  //       medId: d.id,
  //       name: d.name,
  //       dosage: d.dosage,
  //       dose: d.at,
  //       slot: 0,
  //       mode: mode,
  //     );
  //   }
  //
  //   final pending = await _plugin.pendingNotificationRequests();
  //   debugPrint('[DoseSync] count=${pending.length}');
  // }
  Future<void> reinit() async {
    _ready = false;
    await init();
  }

  Future<List<String>> syncMine(List<dynamic> myMeds) async {
    await init();
    await _plugin.cancelAll();
    final now = DateTime.now();
    final mode = await _scheduleMode();

    // Doses already taken / skipped, so they are never re-armed.
    final logs = await _doseLogsSince(now.subtract(const Duration(days: 2)));

    // Past doses stay eligible for a short window so their missed reminders are
    // re-armed when the app re-syncs while the dose is still unlogged.
    final from = now.subtract(
      Duration(minutes: _missedGraceMinutes + _missedRepeats * _missedInterval),
    );

    // Every unlogged dose of every scheduled time, across the next days.
    final doses = <({
      String id,
      String name,
      String dosage,
      DateTime at,
      int index,
      String reminderMode,
    })>[];
    for (final m in myMeds) {
      final medId = m.id as String;
      final List<String> times = List<String>.from(
        m.scheduleTimes ?? const <String>[],
      );
      if (times.isEmpty) continue;

      final upcoming = DoseSchedule.upcomingDoses(
        scheduleTimes: times,
        recurrence: '${m.recurrence ?? 'daily'}',
        frequency: '${m.frequency ?? ''}',
        daysOfWeek: (m.daysOfWeek as List?)?.cast<int>(),
        startDate: (m.startDate as DateTime?) ?? now,
        endDate: m.endDate as DateTime?,
        handledDoses: _handledDoses(medId, logs),
        now: from,
        limit: _slots,
      );

      for (var i = 0; i < upcoming.length; i++) {
        doses.add((
          id: medId,
          name: '${m.medicationName}',
          dosage: '${m.dosage}',
          at: upcoming[i],
          // keeps the 09:00 and 12:00 notifications of one med apart
          index: i,
          reminderMode: '${m.reminderMode ?? 'continuous'}',
        ));
      }
    }
    doses.sort((a, b) => a.at.compareTo(b.at));

    // final scheduled = <String>[];
    // for (final d in doses.take(
    //   _maxPending ~/ (1 + _missedRepeats + _countdownMinutes),
    // )) {
    //   await _scheduleDose(
    //     medId: d.id,
    //     name: d.name,
    //     dosage: d.dosage,
    //     dose: d.at,
    //     slot: 0,
    //     mode: mode,
    //   );
    //   scheduled.add(d.id);
    //   try {
    //     await Supabase.instance.client
    //         .from('medications')
    //         .update({'is_synced': true})
    //         .eq('id', d.id);
    //   } catch (e) {
    //     debugPrint('[DoseSync] mark synced failed for ${d.id}: $e');
    //   }
    // }
    // Fair-share budget: every upcoming dose (across all medications and all
    // of their schedule times) gets an equal share of the 60 slots iOS allows,
    // nearest doses first, so more medications or more times per day shrink
    // every dose evenly instead of starving the ones at the end of the list.
    final scheduled = <String>[];
    var budget = _maxPending;
    for (var i = 0; i < doses.length; i++) {
      final d = doses[i];
      final repeats = _missedRepeatsFor(d.reminderMode);
      final missedInterval = _missedIntervalFor(d.reminderMode);
      final preMarks = _countdownMinutes ~/ _repeatInterval;
      final desired = preMarks + repeats;
      final dosesLeft = doses.length - i;
      final share = budget ~/ dosesLeft;
      final cap = share <= 0 ? 0 : (share < desired ? share : desired);
      if (cap <= 0) break;
      budget -= await _scheduleDose(
        medId: d.id,
        name: d.name,
        dosage: d.dosage,
        dose: d.at,
        doseIndex: d.index,
        mode: mode,
        repeats: repeats,
        missedInterval: missedInterval,
        maxNotifications: cap,
      );
      scheduled.add(d.id);
    }
    if (scheduled.isNotEmpty) {
      try {
        final response = await Supabase.instance.client
            .from('medications')
            .update({'is_synced': true})
            .inFilter('id', scheduled.toSet().toList())
            .select();

        // final response = await Supabase.instance.client
        //     .from('medications')
        //     .update({'is_synced': true})
        //     .eq('id', scheduled)
        //     .select();
        debugPrint('Updated rows: $response');
        print(scheduled);
      } catch (e) {
        debugPrint('[DoseSync] mark synced failed: $e');
      }
    }
    final pending = await _plugin.pendingNotificationRequests();
    await pruneTray();
    debugPrint('[DoseSync] count=${pending.length}');
    return scheduled;
  }

  /// Dose logs since [since] for every medication, fetched once per sync.
  Future<List<Map<String, dynamic>>> _doseLogsSince(DateTime since) async {
    try {
      final rows = await Supabase.instance.client
          .from('dose_logs')
          .select('medication_id, scheduled_at, status')
          .inFilter('status', ['taken', 'not_taken', 'skipped', 'missed'])
          .gte('scheduled_at', since.toUtc().toIso8601String());
      return List<Map<String, dynamic>>.from(rows);
    } catch (e) {
      debugPrint('[DoseSync] dose log fetch failed: $e');
      return const [];
    }
  }

  /// The doses of [medId] that were already taken or marked not taken.
  Set<DateTime> _handledDoses(String medId, List<Map<String, dynamic>> logs) {
    final out = <DateTime>{};
    for (final row in logs) {
      if ('${row['medication_id']}' != medId) continue;
      final at = DateTime.tryParse('${row['scheduled_at']}')?.toLocal();
      if (at == null) continue;
      out.add(DoseSchedule.atMinute(at));
    }
    return out;
  }

  // Future<void> _scheduleDose({
  //   required String medId,
  //   required String name,
  //   required String dosage,
  //   required DateTime dose,
  //   required int slot,
  //   required AndroidScheduleMode mode,
  //   int repeats = _missedRepeats,
  // }) async {
  //   final now = DateTime.now();
  //   final start = dose.subtract(const Duration(minutes: _countdownMinutes));
  //   final label = dosage.isEmpty ? name : '$name $dosage';
  //   final body = '$label\nScheduled for ${DateFormat.jm().format(dose)}';
  //
  //   if (!start.isAfter(now)) {
  //     await _plugin.show(
  //       _id(medId, slot),
  //       'Medication due',
  //       body,
  //       _details(dose, body: body, timeout: dose.difference(now), medId: medId),
  //       payload: medId,
  //     );
  //   } else if (!Platform.isIOS) {
  //     // Android only: one notification at T-2 with the ticking countdown
  //     await _plugin.zonedSchedule(
  //       _id(medId, slot),
  //       'Medication due',
  //       body,
  //       tz.TZDateTime.from(start, tz.local),
  //       _details(dose, body: body, medId: medId),
  //       payload: medId,
  //       androidScheduleMode: mode,
  //       uiLocalNotificationDateInterpretation:
  //           UILocalNotificationDateInterpretation.absoluteTime,
  //     );
  //   }
  //   if (Platform.isIOS) {
  //     for (var m = _countdownMinutes; m >= 1; m--) {
  //       final at = dose.subtract(Duration(minutes: m));
  //       if (!at.isAfter(now)) continue;
  //       final id = _repeatId(medId, 50 + m);
  //       final image = await _badgeFile(id, missed: false);
  //       await _plugin.zonedSchedule(
  //         id,
  //         'Medication due in $m min',
  //         body,
  //         tz.TZDateTime.from(at, tz.local),
  //         _details(dose, body: body, medId: medId, imagePath: image),
  //         payload: medId,
  //         androidScheduleMode: mode,
  //         uiLocalNotificationDateInterpretation:
  //             UILocalNotificationDateInterpretation.absoluteTime,
  //       );
  //     }
  //   }
  //   for (var r = 0; r < _missedRepeats; r++) {
  //     //   final at = dose.add(Duration(minutes: r));
  //     final at = dose.add(Duration(minutes: _missedGraceMinutes + r));
  //     await _plugin.zonedSchedule(
  //       _repeatId(medId, r),
  //       'Medication missed',
  //       body,
  //       tz.TZDateTime.from(at, tz.local),
  //       _details(at, body: body, missed: true),
  //       payload: medId,
  //       androidScheduleMode: mode,
  //       uiLocalNotificationDateInterpretation:
  //           UILocalNotificationDateInterpretation.absoluteTime,
  //     );
  //   }
  //   for (var r = 0; r < repeats; r++) {
  //     final at = dose.add(Duration(minutes: _missedGraceMinutes + r));
  //     if (!at.isAfter(now)) continue;
  //     final id = _repeatId(medId, r);
  //     final image = await _badgeFile(id, missed: true);
  //     await _plugin.zonedSchedule(
  //       id,
  //       'Medication missed',
  //       body,
  //       tz.TZDateTime.from(at, tz.local),
  //       _details(
  //         at,
  //         body: body,
  //         medId: medId,
  //         missed: true,
  //         sticky: r == repeats - 1,
  //         imagePath: image,
  //       ),
  //       payload: medId,
  //       androidScheduleMode: mode,
  //       uiLocalNotificationDateInterpretation:
  //           UILocalNotificationDateInterpretation.absoluteTime,
  //     );
  //   }
  // }
  /// Schedules one dose using at most [maxNotifications] notifications (due
  /// now + pre-dose marks + missed repeats) and returns how many were actually
  /// scheduled. Marks nearest the dose win when the budget is tight.
  Future<int> _scheduleDose({
    required String medId,
    required String name,
    required String dosage,
    required DateTime dose,
    required int doseIndex,
    required AndroidScheduleMode mode,
    int repeats = _missedRepeats,
    int missedInterval = _missedInterval,
    int maxNotifications = 99,
  }) async {
    final now = DateTime.now();
    final start = dose.subtract(const Duration(minutes: _countdownMinutes));
    final label = dosage.isEmpty ? name : '$name $dosage';
    final body = '$label • Scheduled for ${DateFormat.jm().format(dose)}';
    var left = maxNotifications;
    var sent = 0;

    // Already inside the 15-minute window and still before the dose: show now
    if (left > 0 && dose.isAfter(now) && !start.isAfter(now)) {
      final id = _id(medId, doseIndex * 10);
      final remaining = dose.difference(now).inMilliseconds;
      final step = const Duration(minutes: _repeatInterval).inMilliseconds;
      await _plugin.show(
        id,
        'Medication due',
        body,
        _details(
          dose,
          body: body,
          // disappears when the next reminder arrives
          timeout: Duration(
            milliseconds: remaining % step == 0 ? step : remaining % step,
          ),
          medId: medId,
        ),
        payload: medId,
      );
      sent++;
      left--;
    }

    // Reminders at 15, 10 and 5 minutes before the dose (Android and iOS)
    final marks = <int>[];
    for (var m = _countdownMinutes; m >= 1; m -= _repeatInterval) {
      if (dose.subtract(Duration(minutes: m)).isAfter(now)) marks.add(m);
    }
    marks.sort(); // nearest mark (T-5) first
    for (final m in marks) {
      if (left <= 0) break;
      final at = dose.subtract(Duration(minutes: m));
      final id = _repeatId(medId, doseIndex, 50 + m);
      await _plugin.zonedSchedule(
        id,
        'Medication due in $m min',
        body,
        tz.TZDateTime.from(at, tz.local),
        _details(
          dose,
          body: body,
          medId: medId,
          timeout: const Duration(minutes: _repeatInterval),
        ),
        payload: medId,
        androidScheduleMode: mode,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
      );
      sent++;
      left--;
    }

    // Missed reminders: every [missedInterval] minutes (1 minute for
    // continuous, 30 minutes for intermittent), on both Android and iOS, and
    // separately for each schedule time of the medication. Only the last one
    // scheduled is sticky, even when the budget cut the list short.
    final missed = <({int r, DateTime at})>[];
    for (var r = 0; r < repeats; r++) {
      final at = dose.add(
        Duration(minutes: _missedGraceMinutes + r * missedInterval),
      );
      if (at.isAfter(now)) missed.add((r: r, at: at));
    }
    final take = missed.length < left ? missed.length : left;
    for (var k = 0; k < take; k++) {
      final item = missed[k];
      final id = _repeatId(medId, doseIndex, item.r);
      await _plugin.zonedSchedule(
        id,
        'Medication missed',
        body,
        tz.TZDateTime.from(item.at, tz.local),
        _details(
          item.at,
          body: body,
          medId: medId,
          missed: true,
          missedInterval: missedInterval,
          sticky: k == take - 1,
        ),
        payload: medId,
        androidScheduleMode: mode,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
      );
      sent++;
    }
    return sent;
  }

  tz.Location _resolveLocation(String id) {
    // Old names that phones still report, mapped to the names the package knows
    const aliases = {
      'Asia/Calcutta': 'Asia/Kolkata',
      'Asia/Saigon': 'Asia/Ho_Chi_Minh',
      'Asia/Katmandu': 'Asia/Kathmandu',
      'Asia/Rangoon': 'Asia/Yangon',
      'Europe/Kiev': 'Europe/Kyiv',
      'America/Buenos_Aires': 'America/Argentina/Buenos_Aires',
      'Atlantic/Faeroe': 'Atlantic/Faroe',
      'Pacific/Samoa': 'Pacific/Pago_Pago',
    };

    for (final name in [id, aliases[id]]) {
      if (name == null) continue;
      try {
        return tz.getLocation(name);
      } catch (_) {}
    }
    return tz.UTC; // last resort
  }

  Future<void> init() async {
    if (_ready) return;

    tzdata.initializeTimeZones();
    // In newer flutter_timezone versions this returns an object: use .identifier
    final zone = await FlutterTimezone.getLocalTimezone();
    //tz.setLocalLocation(tz.getLocation(zone));
    tz.setLocalLocation(_resolveLocation(zone.identifier));
    // await _plugin.initialize(
    //   const InitializationSettings(
    //     android: AndroidInitializationSettings('@mipmap/ic_launcher'),
    //     iOS: DarwinInitializationSettings(
    //       requestAlertPermission: false,
    //       requestBadgePermission: false,
    //       requestSoundPermission: false,
    //     ),
    //   ),
    //   onDidReceiveNotificationResponse: (r) {
    //     // r.payload == medication id. Navigate to the dashboard here if you want.
    //   },
    // );
    await _plugin.initialize(
      InitializationSettings(
        //   android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
        android: const AndroidInitializationSettings(
          '@drawable/ic_stat_notification',
        ),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
          notificationCategories: [
            DarwinNotificationCategory(
              _iosCategory,
              actions: [
                DarwinNotificationAction.plain(
                  _actionLog,
                  'Log',
                  options: {DarwinNotificationActionOption.foreground},
                ),
                DarwinNotificationAction.plain(
                  _actionSkip,
                  'Skip',
                  options: {DarwinNotificationActionOption.foreground},
                ),
              ],
            ),
          ],
        ),
      ),
      onDidReceiveNotificationResponse: _onResponse,
    );
    _ready = true;
  }

  Future<void> debugLog([String tag = '']) async {
    await init();
    final pending = await _plugin.pendingNotificationRequests();
    final active = await _plugin.getActiveNotifications();

    final buf = StringBuffer('[DoseNotif]$tag\n');
    buf.writeln('PENDING (scheduled, not fired yet): ${pending.length}');
    for (final p in pending) {
      buf.writeln('  id=${p.id} | ${p.title} | payload=${p.payload}');
    }
    buf.writeln('ACTIVE (in tray now): ${active.length}');
    for (final a in active) {
      buf.writeln('  id=${a.id} | ${a.title} | channel=${a.channelId}');
    }
    debugPrint(buf.toString());
  }

  Future<void> _onResponse(NotificationResponse r) async {
    final medId = r.payload;
    final action = r.actionId;
    debugPrint('[_onResponse] canExact=${r.id}');
    debugPrint('[_onResponse] canExact=${r.notificationResponseType.name}');
    debugPrint('[_onResponse] canExact=${r.input}');
    debugPrint('[_onResponse] canExact=${r.payload}');

    if (medId == null || (action != _actionLog && action != _actionSkip))
      return;

    if (onAction == null) {
      _pendingAction = (medId, action!);
      return;
    }
    await onAction!(medId, action == _actionLog ? 'log' : 'skip');
  }

  /// Call once after you set onAction (handles a cold start from a button tap)
  Future<void> flushPendingAction() async {
    final p = _pendingAction;
    if (p == null || onAction == null) return;
    _pendingAction = null;
    await onAction!(p.$1, p.$2 == _actionLog ? 'log' : 'skip');
  }

  Future<String?> _badgeFile(int id, {required bool missed}) async {
    if (!Platform.isIOS) return null;
    final asset = missed ? 'badge_missed.png' : 'badge_due.png';
    final data = await rootBundle.load('assets/$asset');
    // iOS moves an attached file, so each notification needs its own copy
    final file = File('${Directory.systemTemp.path}/${id}_$asset');
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.path;
  }

  Future<void> requestPermissions() async {
    await init();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await android?.requestNotificationsPermission();
    await android?.requestExactAlarmsPermission();

    final ios = _plugin
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >();
    await ios?.requestPermissions(alert: true, badge: true, sound: true);
  }

  // ---------- ids ----------
  int _id(String medId, int slot) =>
      (medId.hashCode.abs() % 100000) * 100 + slot;

  // ---------- details ----------
  // NotificationDetails _details(DateTime doseLocal) {
  //   return NotificationDetails(
  //     android: AndroidNotificationDetails(
  //       'dose_countdown',
  //       'Dose countdown',
  //       channelDescription: 'Countdown shown before a medication dose',
  //       importance: Importance.high,
  //       priority: Priority.high,
  //       ongoing: true,
  //       autoCancel: false,
  //       usesChronometer: true,
  //       chronometerCountDown: true,
  //       when: doseLocal.millisecondsSinceEpoch,
  //       timeoutAfter: (_countdownMinutes + 1) * 60 * 1000,
  //       category: AndroidNotificationCategory.reminder,
  //     ),
  //     iOS: const DarwinNotificationDetails(
  //       presentAlert: true,
  //       presentSound: true,
  //       interruptionLevel: InterruptionLevel.timeSensitive,
  //     ),
  //   );
  // }
  NotificationDetails _details(
    DateTime dose, {
    required String body,
    bool missed = false,
    bool sticky = false,
    String? medId,
    Duration? timeout,
    String? imagePath,
    int missedInterval = _missedInterval,
  }) {
    final color = missed ? const Color(0xFFD32F2F) : const Color(0xFF00796B);
    return NotificationDetails(
      android: AndroidNotificationDetails(
        icon: '@drawable/ic_stat_notification',
        largeIcon: const DrawableResourceAndroidBitmap('@mipmap/launcher_icon'),
        styleInformation: BigTextStyleInformation(
          body,
          htmlFormatBigText: false,
        ),
        missed ? 'dose_missed' : 'dose_countdown',
        missed ? 'Missed dose' : 'Dose reminder',
        channelDescription: 'Medication reminders',
        importance: Importance.max,
        priority: Priority.max,
        ongoing: true,
        autoCancel: false,
        color: color,
        subText: missed
            ? 'Missed • reminding every $missedInterval min'
            : 'Reminder active • every $_repeatInterval min',
        //styleInformation: BigTextStyleInformation(body),
        // Remove these three lines if you don't want the countdown in the header
        usesChronometer: true,
        chronometerCountDown: !missed,
        when: dose.millisecondsSinceEpoch,
        // timeoutAfter: missed
        //     ? const Duration(hours: 1).inMilliseconds
        //     : (timeout ?? const Duration(minutes: _countdownMinutes))
        //           .inMilliseconds,
        // timeoutAfter: missed
        //     ? const Duration(minutes: 1).inMilliseconds
        //     : (timeout ?? const Duration(minutes: _countdownMinutes))
        //           .inMilliseconds,
        timeoutAfter: sticky
            ? null
            : missed
            ? Duration(minutes: missedInterval).inMilliseconds
            : (timeout ?? const Duration(minutes: _countdownMinutes))
                  .inMilliseconds,
        category: AndroidNotificationCategory.reminder,
        sound: const RawResourceAndroidNotificationSound('missed_checkin'),
        audioAttributesUsage: AudioAttributesUsage.notification,
        playSound: true,
        enableVibration: true,
        actions: const [
          AndroidNotificationAction(
            _actionLog,
            'Log',
            showsUserInterface: true,
            cancelNotification: true,
          ),
          AndroidNotificationAction(
            _actionSkip,
            'Skip',
            showsUserInterface: true,
            cancelNotification: true,
          ),
        ],
      ),
      // iOS: const DarwinNotificationDetails(
      //   presentAlert: true,
      //   presentSound: true,
      //
      //   sound: 'missed_checkin.aiff',
      //   categoryIdentifier: _iosCategory,
      //   interruptionLevel: InterruptionLevel.timeSensitive,
      // ),
      // iOS: DarwinNotificationDetails(
      //   presentAlert: true,
      //   presentSound: true,
      //   sound: 'missed_checkin.aiff',
      //   categoryIdentifier: _iosCategory,
      //   threadIdentifier: medId == null ? 'dose' : 'dose_$medId',
      //   // 'dose_actions'
      //   interruptionLevel: InterruptionLevel.timeSensitive,
      // ),
      iOS: DarwinNotificationDetails(
        presentAlert: true,
        presentSound: true,
        sound: 'missed_checkin.aiff',
        categoryIdentifier: _iosCategory,
        threadIdentifier: medId == null ? 'dose' : 'dose_$medId',
        interruptionLevel: InterruptionLevel.timeSensitive,
        subtitle: missed
            ? '⏱ MISSED • Hold to Log or Skip'
            : '⏱ Hold to Log or Skip',

        // attachments: imagePath == null
        //     ? null
        //     : [DarwinNotificationAttachment(imagePath)],
      ),
    );
  }

  Future<void> pruneTray() async {
    await init();
    final active = await _plugin.getActiveNotifications();

    // Keep only the newest visible "missed" card PER medication. Doing this
    // globally let one medication's missed card cancel another medication's
    // reminders (and its own next dose's due card).
    final newestMissed = <String, int>{};
    final stale = <int>[];
    for (final a in active) {
      if (a.title != 'Medication missed' || a.id == null) continue;
      final key = a.payload ?? '';
      final prev = newestMissed[key];
      if (prev == null) {
        newestMissed[key] = a.id!;
      } else if (a.id! > prev) {
        stale.add(prev);
        newestMissed[key] = a.id!;
      } else {
        stale.add(a.id!);
      }
    }
    for (final id in stale) {
      await _plugin.cancel(id);
    }
  }

  Future<AndroidScheduleMode> _scheduleMode() async {
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    var canExact = await android?.canScheduleExactNotifications() ?? false;
    if (!canExact) {
      await android?.requestExactAlarmsPermission();
      canExact = await android?.canScheduleExactNotifications() ?? false;
    }
    debugPrint('[DoseSync] canExact=$canExact');
    return canExact
        ? AndroidScheduleMode.exactAllowWhileIdle
        : AndroidScheduleMode.inexactAllowWhileIdle;
  }

  // ---------- schedule ----------
  Future<void> scheduleMedication({
    required String medId,
    required String name,
    required String dosage,
    required DateTime firstDoseUtc,
    required String recurrence,
    required List<int> daysOfWeek,
  }) async {
    await init();
    await cancelMedication(medId);

    final doses = _occurrences(
      firstDoseUtc.toLocal(),
      recurrence,
      daysOfWeek,
      _slots,
    );
    final now = DateTime.now();
    final mode = await _scheduleMode();

    for (var i = 0; i < doses.length; i++) {
      final dose = doses[i];
      if (!dose.isAfter(now)) continue;

      final start = dose.subtract(const Duration(minutes: _countdownMinutes));
      final timeText = DateFormat.jm().format(dose);
      final label = dosage.isEmpty ? name : '$name $dosage';
      //  final body = '$label\nScheduled for $timeText';
      final body = Platform.isIOS
          ? '$label\nScheduled for ${DateFormat.jm().format(dose)}\nPull down to Log or Skip'
          : '$label\nScheduled for ${DateFormat.jm().format(dose)}';

      if (!start.isAfter(now)) {
        final id = _id(medId, _slots);
        final image = await _badgeFile(id, missed: false);
        // Already inside the 15-minute window: show right away
        await _plugin.show(
          _id(medId, i),
          'Medication due',
          body,
          _details(
            dose,
            body: body,
            timeout: dose.difference(now),
            medId: medId,
            // imagePath: image,
          ),
          payload: medId,
        );
      } else {
        // Appears 15 minutes before the dose
        await _plugin.zonedSchedule(
          _id(medId, i),
          'Medication due',
          body,
          tz.TZDateTime.from(start, tz.local),
          _details(dose, body: body, medId: medId),
          payload: medId,
          androidScheduleMode: mode,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
        );
      }

      // Missed state: appears at the dose time (red on Android)
      await _plugin.zonedSchedule(
        _id(medId, 50 + i),
        'Medication missed',
        body,
        //  tz.TZDateTime.from(dose, tz.local),
        tz.TZDateTime.from(
          dose.add(const Duration(minutes: _missedGraceMinutes)),
          tz.local,
        ),
        _details(dose, body: body, missed: true, medId: medId),
        payload: medId,
        androidScheduleMode: mode,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
      );
    }
  }

  /// Re-sync everything assigned to me (call on app start and when meds change)

  // Future<void> syncMine(List<dynamic> myMeds) async {
  //   await init();
  //   for (final m in myMeds) {
  //     final DateTime? next = m.nextDoseToday;
  //     if (next == null) continue;
  //     await scheduleMedication(
  //       medId: m.id as String,
  //       name: m.medicationName as String,
  //       dosage: '${m.dosage}',
  //       firstDoseUtc: next.toUtc(),
  //       recurrence: 'once',
  //       // unknown value: only this one dose is scheduled
  //       daysOfWeek: const [],
  //     );
  //   }
  //   final pending = await _plugin.pendingNotificationRequests();
  //   debugPrint(
  //     '[DoseSync] pending: ${pending.map((p) => '${p.id}:${p.title}').toList()}',
  //   );
  // }

  // Future<void> cancelMedication(String medId) async {
  //   for (var i = 0; i < _slots; i++) {
  //     await _plugin.cancel(_id(medId, i));
  //   }
  // }
  /// Cancels every pending or visible notification that belongs to [medId].
  /// Matching on the payload keeps this exact however many doses of the day
  /// the medication has.
  Future<void> cancelMedication(String medId) async {
    await init();
    final pending = await _plugin.pendingNotificationRequests();
    for (final p in pending) {
      if (p.payload == medId) await _plugin.cancel(p.id);
    }
    final active = await _plugin.getActiveNotifications();
    for (final a in active) {
      final id = a.id;
      if (id == null) continue;
      // Android does not expose the payload on active notifications, so fall
      // back to the deterministic ids this medication can own.
      if (a.payload == medId || (a.payload == null && _ownedId(medId, id))) {
        await _plugin.cancel(id);
      }
    }
  }

  bool _ownedId(String medId, int id) {
    for (var d = 0; d <= _slots; d++) {
      if (id == _id(medId, d) ||
          id == _id(medId, 50 + d) ||
          id == _id(medId, d * 10)) {
        return true;
      }
      for (var r = 0; r <= 100; r++) {
        if (id == _repeatId(medId, d, r)) return true;
      }
    }
    return false;
  }

  // ---------- push payload ----------
  /// Call from FCM foreground and background handlers
  Future<void> handleMessage(Map<String, dynamic> data) async {
    final action = data['action'];
    if (action != 'medication_assigned' && action != 'medication_countdown') {
      return;
    }

    final medId = data['medication_id']?.toString();
    final due = DateTime.tryParse('${data['scheduled_at']}');
    if (medId == null || due == null) return;

    final days = '${data['days_of_week'] ?? ''}'
        .split(',')
        .where((s) => s.isNotEmpty)
        .map(int.parse)
        .toList();

    await scheduleMedication(
      medId: medId,
      name: '${data['medication_name'] ?? 'Medication'}',
      dosage: '${data['dosage'] ?? ''}',
      firstDoseUtc: due,
      recurrence: '${data['recurrence'] ?? 'daily'}',
      daysOfWeek: days,
    );
  }

  // ---------- recurrence (local calendar math, safe across DST) ----------
  List<DateTime> _occurrences(
    DateTime first,
    String recurrence,
    List<int> days,
    int count,
  ) {
    final out = <DateTime>[first];
    var cur = first;

    while (out.length < count) {
      DateTime next;
      switch (recurrence) {
        case 'daily':
          next = DateTime(
            cur.year,
            cur.month,
            cur.day + 1,
            cur.hour,
            cur.minute,
          );
          break;
        case 'every_other_day':
          next = DateTime(
            cur.year,
            cur.month,
            cur.day + 2,
            cur.hour,
            cur.minute,
          );
          break;
        case 'weekly':
          if (days.isEmpty) {
            next = DateTime(
              cur.year,
              cur.month,
              cur.day + 7,
              cur.hour,
              cur.minute,
            );
          } else {
            final sorted = [...days]..sort();
            final wd = cur.weekday % 7; // Sunday = 0
            final nextDay = sorted.firstWhere(
              (d) => d > wd,
              orElse: () => sorted.first + 7,
            );
            next = DateTime(
              cur.year,
              cur.month,
              cur.day + (nextDay - wd),
              cur.hour,
              cur.minute,
            );
          }
          break;
        case 'monthly':
          next = DateTime(
            cur.year,
            cur.month + 1,
            cur.day,
            cur.hour,
            cur.minute,
          );
          break;
        default:
          return out;
      }
      out.add(next);
      cur = next;
    }
    return out;
  }
}

// import 'dart:io';
// import 'dart:ui';
//
// import 'package:flutter/foundation.dart';
// import 'package:flutter_local_notifications/flutter_local_notifications.dart';
// import 'package:flutter_timezone/flutter_timezone.dart';
// import 'package:intl/intl.dart';
// import 'package:supabase_flutter/supabase_flutter.dart';
// import 'package:timezone/data/latest.dart' as tzdata;
// import 'package:timezone/timezone.dart' as tz;
// import 'package:well_check_v3/core/data/medication_provider.dart';
//
// class DoseNotificationService {
//   DoseNotificationService._();
//
//   static final instance = DoseNotificationService._();
//   static const _countdownMinutes = 15; // reminder window before the dose
//   static const _repeatInterval = 5; // minutes between reminders
//   //static const _countdownMinutes = 2;
//   static const _slots = 7; // how many upcoming doses to schedule
//   static const _missedGraceMinutes = 5;
//   final _plugin = FlutterLocalNotificationsPlugin();
//   bool _ready = false;
//   static const _maxPending = 60; // iOS cap is 64, leave headroom
//   static const _missedRepeats = 20; // reminders after the dose time
//
//   int _repeatId(String medId, int doseIndex, int r) =>
//       10000000 + (medId.hashCode.abs() % 100000) * 1000 + doseIndex * 100 + r;
//   static const _actionLog = 'dose_log';
//   static const _actionSkip = 'dose_skip';
//   static const _iosCategory = 'dose_actions';
//
//   /// Set this from your app (see step 5)
//   Future<void> Function(String medId, String action)? onAction;
//   (String, String)? _pendingAction;
//
//   // Future<void> syncMine(List<dynamic> myMeds) async {
//   //   await init();
//   //   await _plugin
//   //       .cancelAll(); // or cancelMedication(id) per med if you have other notifications
//   //   final now = DateTime.now();
//   //   final mode = await _scheduleMode();
//   //
//   //   final doses = <({String id, String name, String dosage, DateTime at})>[];
//   //   for (final m in myMeds) {
//   //     final DateTime? next = m.nextDoseToday;
//   //     if (next == null || !next.isAfter(now)) continue;
//   //     doses.add((
//   //       id: m.id as String,
//   //       name: m.medicationName as String,
//   //       dosage: '${m.dosage}',
//   //       at: next.toLocal(),
//   //     ));
//   //   }
//   //   doses.sort((a, b) => a.at.compareTo(b.at));
//   //
//   //   // // 2 notifications per dose
//   //   // for (final d in doses.take(_maxPending ~/ (1 + _missedRepeats))) {
//   //   //   await _scheduleDose(
//   //   //     medId: d.id,
//   //   //     name: d.name,
//   //   //     dosage: d.dosage,
//   //   //     dose: d.at,
//   //   //     slot: 0,
//   //   //     mode: mode,
//   //   //   );
//   //   // }
//   //   for (final d in doses.take(
//   //     _maxPending ~/ (1 + _missedRepeats + _countdownMinutes),
//   //   )) {
//   //     await _scheduleDose(
//   //       medId: d.id,
//   //       name: d.name,
//   //       dosage: d.dosage,
//   //       dose: d.at,
//   //       slot: 0,
//   //       mode: mode,
//   //     );
//   //   }
//   //
//   //   final pending = await _plugin.pendingNotificationRequests();
//   //   debugPrint('[DoseSync] count=${pending.length}');
//   // }
//   Future<void> reinit() async {
//     _ready = false;
//     await init();
//   }
//
//   Future<List<String>> syncMine(List<dynamic> myMeds) async {
//     await init();
//     await _plugin.cancelAll();
//     final now = DateTime.now();
//     final mode = await _scheduleMode();
//
//     final meds = myMeds.whereType<Medication>().toList();
//     final logs = await _fetchDoseLogs(meds);
//
//     // Every upcoming dose that is not logged yet, for each scheduled time of
//     // day, so a 09:00 + 11:00 schedule gets a reminder for both doses.
//     final doses =
//         <({String id, String name, String dosage, DateTime at, int index})>[];
//     for (final m in meds) {
//       final upcoming = _upcomingDoses(m, now, logs, _slots);
//       for (var i = 0; i < upcoming.length; i++) {
//         doses.add((
//           id: m.id,
//           name: m.medicationName,
//           dosage: '${m.dosage}',
//           at: upcoming[i],
//           index: i,
//         ));
//       }
//     }
//     doses.sort((a, b) => a.at.compareTo(b.at));
//
//     // final scheduled = <String>[];
//     // for (final d in doses.take(
//     //   _maxPending ~/ (1 + _missedRepeats + _countdownMinutes),
//     // )) {
//     //   await _scheduleDose(
//     //     medId: d.id,
//     //     name: d.name,
//     //     dosage: d.dosage,
//     //     dose: d.at,
//     //     slot: 0,
//     //     mode: mode,
//     //   );
//     //   scheduled.add(d.id);
//     //   try {
//     //     await Supabase.instance.client
//     //         .from('medications')
//     //         .update({'is_synced': true})
//     //         .eq('id', d.id);
//     //   } catch (e) {
//     //     debugPrint('[DoseSync] mark synced failed for ${d.id}: $e');
//     //   }
//     // }
//     final scheduled = <String>[];
//     var budget = _maxPending;
//     for (var i = 0; i < doses.length; i++) {
//       final d = doses[i];
//       final repeats = i == 0
//           ? 30
//           : 3; // nearest dose gets 30 minutes of reminders
//       // final cost = 1 + _countdownMinutes + repeats;
//       final cost = 1 + (_countdownMinutes ~/ _repeatInterval) + repeats;
//       if (cost > budget) break;
//       budget -= cost;
//
//       await _scheduleDose(
//         medId: d.id,
//         name: d.name,
//         dosage: d.dosage,
//         dose: d.at,
//         doseIndex: d.index,
//         mode: mode,
//         repeats: repeats,
//       );
//       scheduled.add(d.id);
//       // try {
//       //   await Supabase.instance.client
//       //       .from('medications')
//       //       .update({'is_synced': true})
//       //       .eq('id', d.id);
//       // } catch (e) {
//       //   debugPrint('[DoseSync] mark synced failed for ${d.id}: $e');
//       // }
//     }
//     if (scheduled.isNotEmpty) {
//       try {
//         final response = await Supabase.instance.client
//             .from('medications')
//             .update({'is_synced': true})
//             .inFilter('id', scheduled.toList())
//             .select();
//
//         // final response = await Supabase.instance.client
//         //     .from('medications')
//         //     .update({'is_synced': true})
//         //     .eq('id', scheduled)
//         //     .select();
//         debugPrint('Updated rows: $response');
//         print(scheduled);
//       } catch (e) {
//         debugPrint('[DoseSync] mark synced failed: $e');
//       }
//     }
//     final pending = await _plugin.pendingNotificationRequests();
//     await pruneTray();
//     debugPrint('[DoseSync] count=${pending.length}');
//     return scheduled;
//   }
//
//   /// Dose logs for [meds] so a dose that was already taken or skipped does not
//   /// get another reminder.
//   Future<List<DoseLog>> _fetchDoseLogs(List<Medication> meds) async {
//     if (meds.isEmpty) return const [];
//     try {
//       final since = DateTime.now()
//           .subtract(const Duration(days: 1))
//           .toUtc()
//           .toIso8601String();
//       final rows = await Supabase.instance.client
//           .from('dose_logs')
//           .select('*')
//           .inFilter('medication_id', meds.map((m) => m.id).toList())
//           .inFilter('status', ['taken', 'not_taken'])
//           .gte('scheduled_at', since);
//       return rows.map((row) => DoseLog.fromJson(row)).toList();
//     } catch (e) {
//       debugPrint('[DoseSync] dose log fetch failed: $e');
//       return const [];
//     }
//   }
//
//   /// The next [limit] unlogged doses of [m] from [now] onwards, so every
//   /// scheduled time of day and the following days are covered.
//   List<DateTime> _upcomingDoses(
//     Medication m,
//     DateTime now,
//     List<DoseLog> logs,
//     int limit,
//   ) {
//     final out = <DateTime>[];
//     for (var i = 0; out.length < limit && i < 60; i++) {
//       final day = DateTime(now.year, now.month, now.day + i);
//       for (final dose in m.scheduledDosesForDate(day)) {
//         if (!dose.isAfter(now)) continue;
//         final logged = m.isDoseLogged(dose, logs);
//         // debugPrint(
//         //   '[DoseCheck] med=${m.id} '
//         //   'dose=${dose.toUtc().toIso8601String()} logged=$logged',
//         // );
//         //  if (m.isDoseLogged(dose, logs)) continue;
//         if (_alreadyLogged(m, dose, logs)) continue;
//         out.add(dose);
//       }
//     }
//     return out;
//   }
//
//   bool _alreadyLogged(Medication m, DateTime dose, List<DoseLog> logs) {
//     // A log up to 3 hours before the dose counts for it
//     var from = dose.subtract(const Duration(hours: 3));
//
//     // ...but a log at or before an earlier dose time doesn't
//     for (var back = 0; back <= 1; back++) {
//       final day = DateTime(dose.year, dose.month, dose.day - back);
//       for (final other in m.scheduledDosesForDate(day)) {
//         if (!other.isBefore(dose)) continue;
//         final afterOther = other.add(const Duration(minutes: 1));
//         if (afterOther.isAfter(from)) from = afterOther;
//       }
//     }
//     final to = dose.add(const Duration(minutes: 1));
//
//     return logs.any((log) {
//       final at = log.scheduledAt;
//       return log.medicationId == m.id &&
//           at != null &&
//           !at.isBefore(from) &&
//           at.isBefore(to);
//     });
//   }
//
//   Future<void> _scheduleDose({
//     required String medId,
//     required String name,
//     required String dosage,
//     required DateTime dose,
//     required int doseIndex,
//     required AndroidScheduleMode mode,
//     int repeats = _missedRepeats,
//   }) async {
//     final now = DateTime.now();
//     final start = dose.subtract(const Duration(minutes: _countdownMinutes));
//     final label = dosage.isEmpty ? name : '$name $dosage';
//     //final body = '$label\nScheduled for ${DateFormat.jm().format(dose)}';
//     final body = '$label • Scheduled for ${DateFormat.jm().format(dose)}';
//
//     if (!start.isAfter(now)) {
//       // await _plugin.show(
//       //   _id(medId, doseIndex * 10),
//       //   'Medication due',
//       //   body,
//       //   _details(dose, body: body, timeout: dose.difference(now), medId: medId),
//       //   payload: medId,
//       // );
//       final left = dose.difference(now).inMilliseconds;
//       final step = const Duration(minutes: _repeatInterval).inMilliseconds;
//       await _plugin.show(
//         _id(medId, doseIndex * 10),
//         'Medication due',
//         body,
//         _details(
//           dose,
//           body: body,
//           // disappears when the next reminder arrives
//           timeout: Duration(
//             milliseconds: left % step == 0 ? step : left % step,
//           ),
//           medId: medId,
//         ),
//         payload: medId,
//       );
//       // } else {
//       //   await _plugin.zonedSchedule(
//       //     _id(medId, slot),
//       //     'Medication due',
//       //     body,
//       //     tz.TZDateTime.from(start, tz.local),
//       //     _details(dose, body: body),
//       //     payload: medId,
//       //     androidScheduleMode: mode,
//       //     uiLocalNotificationDateInterpretation:
//       //         UILocalNotificationDateInterpretation.absoluteTime,
//       //   );
//       // }
//     } else if (!Platform.isIOS) {
//       // Android only: one notification at T-2 with the ticking countdown
//       await _plugin.zonedSchedule(
//         _id(medId, doseIndex * 10),
//         'Medication due',
//         body,
//         tz.TZDateTime.from(start, tz.local),
//         _details(dose, body: body, medId: medId),
//         payload: medId,
//         androidScheduleMode: mode,
//         uiLocalNotificationDateInterpretation:
//             UILocalNotificationDateInterpretation.absoluteTime,
//       );
//     }
//     if (Platform.isIOS) {
//       // for (var m = _countdownMinutes; m >= 1; m--) {
//       //   final at = dose.subtract(Duration(minutes: m));
//       //   if (!at.isAfter(now)) continue;
//       //   await _plugin.zonedSchedule(
//       //     _repeatId(medId, doseIndex, 50 + m),
//       //     'Medication due in $m min',
//       //     body,
//       //     tz.TZDateTime.from(at, tz.local),
//       //     _details(dose, body: body, medId: medId),
//       //     payload: medId,
//       //     androidScheduleMode: mode,
//       //     uiLocalNotificationDateInterpretation:
//       //         UILocalNotificationDateInterpretation.absoluteTime,
//       //   );
//       // }
//       if (!start.isAfter(now)) {
//         // Already inside the reminder window: show right away
//         final left = dose.difference(now).inMilliseconds;
//         final step = const Duration(minutes: _repeatInterval).inMilliseconds;
//         await _plugin.show(
//           _id(medId, doseIndex * 10),
//           'Medication due',
//           body,
//           _details(
//             dose,
//             body: body,
//             // disappears when the next reminder arrives
//             timeout: Duration(
//               milliseconds: left % step == 0 ? step : left % step,
//             ),
//             medId: medId,
//           ),
//           payload: medId,
//         );
//       }
//
//       // Android and iOS: reminders at 15, 10 and 5 min before the dose
//       for (var m = _countdownMinutes; m >= 1; m -= _repeatInterval) {
//         final at = dose.subtract(Duration(minutes: m));
//         if (!at.isAfter(now)) continue;
//         await _plugin.zonedSchedule(
//           _repeatId(medId, doseIndex, 50 + m),
//           'Medication due in $m min',
//           body,
//           tz.TZDateTime.from(at, tz.local),
//           _details(
//             dose,
//             body: body,
//             medId: medId,
//             timeout: const Duration(minutes: _repeatInterval),
//           ),
//           payload: medId,
//           androidScheduleMode: mode,
//           uiLocalNotificationDateInterpretation:
//               UILocalNotificationDateInterpretation.absoluteTime,
//         );
//       }
//     }
//     for (var r = 0; r < _missedRepeats; r++) {
//       //   final at = dose.add(Duration(minutes: r));
//       final at = dose.add(Duration(minutes: _missedGraceMinutes + r));
//       await _plugin.zonedSchedule(
//         _repeatId(medId, doseIndex, r),
//         'Medication missed',
//         body,
//         tz.TZDateTime.from(at, tz.local),
//         _details(at, body: body, missed: true),
//         payload: medId,
//         androidScheduleMode: mode,
//         uiLocalNotificationDateInterpretation:
//             UILocalNotificationDateInterpretation.absoluteTime,
//       );
//     }
//     for (var r = 0; r < repeats; r++) {
//       // final at = dose.add(Duration(minutes: r));
//       final at = dose.add(Duration(minutes: _missedGraceMinutes + r));
//       if (!at.isAfter(now)) continue;
//       await _plugin.zonedSchedule(
//         _repeatId(medId, doseIndex, r),
//         'Medication missed',
//         body,
//         tz.TZDateTime.from(at, tz.local),
//         _details(
//           at,
//           body: body,
//           medId: medId,
//           missed: true,
//           sticky: r == repeats - 1,
//         ),
//         payload: medId,
//         androidScheduleMode: mode,
//         uiLocalNotificationDateInterpretation:
//             UILocalNotificationDateInterpretation.absoluteTime,
//       );
//     }
//   }
//
//   tz.Location _resolveLocation(String id) {
//     // Old names that phones still report, mapped to the names the package knows
//     const aliases = {
//       'Asia/Calcutta': 'Asia/Kolkata',
//       'Asia/Saigon': 'Asia/Ho_Chi_Minh',
//       'Asia/Katmandu': 'Asia/Kathmandu',
//       'Asia/Rangoon': 'Asia/Yangon',
//       'Europe/Kiev': 'Europe/Kyiv',
//       'America/Buenos_Aires': 'America/Argentina/Buenos_Aires',
//       'Atlantic/Faeroe': 'Atlantic/Faroe',
//       'Pacific/Samoa': 'Pacific/Pago_Pago',
//     };
//
//     for (final name in [id, aliases[id]]) {
//       if (name == null) continue;
//       try {
//         return tz.getLocation(name);
//       } catch (_) {}
//     }
//     return tz.UTC; // last resort
//   }
//
//   Future<void> init() async {
//     if (_ready) return;
//
//     tzdata.initializeTimeZones();
//     // In newer flutter_timezone versions this returns an object: use .identifier
//     final zone = await FlutterTimezone.getLocalTimezone();
//     //tz.setLocalLocation(tz.getLocation(zone));
//     tz.setLocalLocation(_resolveLocation(zone.identifier));
//     // await _plugin.initialize(
//     //   const InitializationSettings(
//     //     android: AndroidInitializationSettings('@mipmap/ic_launcher'),
//     //     iOS: DarwinInitializationSettings(
//     //       requestAlertPermission: false,
//     //       requestBadgePermission: false,
//     //       requestSoundPermission: false,
//     //     ),
//     //   ),
//     //   onDidReceiveNotificationResponse: (r) {
//     //     // r.payload == medication id. Navigate to the dashboard here if you want.
//     //   },
//     // );
//     await _plugin.initialize(
//       InitializationSettings(
//         //   android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
//         android: const AndroidInitializationSettings(
//           '@drawable/ic_stat_notification',
//         ),
//         iOS: DarwinInitializationSettings(
//           requestAlertPermission: false,
//           requestBadgePermission: false,
//           requestSoundPermission: false,
//           notificationCategories: [
//             DarwinNotificationCategory(
//               _iosCategory,
//               actions: [
//                 DarwinNotificationAction.plain(
//                   _actionLog,
//                   'Log',
//                   options: {DarwinNotificationActionOption.foreground},
//                 ),
//                 DarwinNotificationAction.plain(
//                   _actionSkip,
//                   'Skip',
//                   options: {DarwinNotificationActionOption.foreground},
//                 ),
//               ],
//             ),
//           ],
//         ),
//       ),
//       onDidReceiveNotificationResponse: _onResponse,
//     );
//     _ready = true;
//   }
//
//   Future<void> debugLog([String tag = '']) async {
//     await init();
//     final pending = await _plugin.pendingNotificationRequests();
//     final active = await _plugin.getActiveNotifications();
//
//     final buf = StringBuffer('[DoseNotif]$tag\n');
//     buf.writeln('PENDING (scheduled, not fired yet): ${pending.length}');
//     for (final p in pending) {
//       buf.writeln('  id=${p.id} | ${p.title} | payload=${p.payload}');
//     }
//     buf.writeln('ACTIVE (in tray now): ${active.length}');
//     for (final a in active) {
//       buf.writeln('  id=${a.id} | ${a.title} | channel=${a.channelId}');
//     }
//     debugPrint(buf.toString());
//   }
//
//   Future<void> _onResponse(NotificationResponse r) async {
//     final medId = r.payload;
//     final action = r.actionId;
//     debugPrint('[_onResponse] canExact=${r.id}');
//     debugPrint('[_onResponse] canExact=${r.notificationResponseType.name}');
//     debugPrint('[_onResponse] canExact=${r.input}');
//     debugPrint('[_onResponse] canExact=${r.payload}');
//
//     if (medId == null || (action != _actionLog && action != _actionSkip))
//       return;
//
//     if (onAction == null) {
//       _pendingAction = (medId, action!);
//       return;
//     }
//     await onAction!(medId, action == _actionLog ? 'log' : 'skip');
//   }
//
//   /// Call once after you set onAction (handles a cold start from a button tap)
//   Future<void> flushPendingAction() async {
//     final p = _pendingAction;
//     if (p == null || onAction == null) return;
//     _pendingAction = null;
//     await onAction!(p.$1, p.$2 == _actionLog ? 'log' : 'skip');
//   }
//
//   Future<void> requestPermissions() async {
//     await init();
//     final android = _plugin
//         .resolvePlatformSpecificImplementation<
//           AndroidFlutterLocalNotificationsPlugin
//         >();
//     await android?.requestNotificationsPermission();
//     await android?.requestExactAlarmsPermission();
//
//     final ios = _plugin
//         .resolvePlatformSpecificImplementation<
//           IOSFlutterLocalNotificationsPlugin
//         >();
//     await ios?.requestPermissions(alert: true, badge: true, sound: true);
//   }
//
//   // ---------- ids ----------
//   int _id(String medId, int slot) =>
//       (medId.hashCode.abs() % 100000) * 100 + slot;
//
//   // ---------- details ----------
//   // NotificationDetails _details(DateTime doseLocal) {
//   //   return NotificationDetails(
//   //     android: AndroidNotificationDetails(
//   //       'dose_countdown',
//   //       'Dose countdown',
//   //       channelDescription: 'Countdown shown before a medication dose',
//   //       importance: Importance.high,
//   //       priority: Priority.high,
//   //       ongoing: true,
//   //       autoCancel: false,
//   //       usesChronometer: true,
//   //       chronometerCountDown: true,
//   //       when: doseLocal.millisecondsSinceEpoch,
//   //       timeoutAfter: (_countdownMinutes + 1) * 60 * 1000,
//   //       category: AndroidNotificationCategory.reminder,
//   //     ),
//   //     iOS: const DarwinNotificationDetails(
//   //       presentAlert: true,
//   //       presentSound: true,
//   //       interruptionLevel: InterruptionLevel.timeSensitive,
//   //     ),
//   //   );
//   // }
//   NotificationDetails _details(
//     DateTime dose, {
//     required String body,
//     bool missed = false,
//     bool sticky = false,
//     String? medId,
//     Duration? timeout,
//   }) {
//     final color = missed ? const Color(0xFFD32F2F) : const Color(0xFF00796B);
//     return NotificationDetails(
//       android: AndroidNotificationDetails(
//         icon: '@drawable/ic_stat_notification',
//         largeIcon: const DrawableResourceAndroidBitmap('@mipmap/launcher_icon'),
//         styleInformation: BigTextStyleInformation(
//           body,
//           htmlFormatBigText: false,
//         ),
//         missed ? 'dose_missed' : 'dose_countdown',
//         missed ? 'Missed dose' : 'Dose reminder',
//         channelDescription: 'Medication reminders',
//         importance: Importance.max,
//         priority: Priority.max,
//         ongoing: true,
//         autoCancel: false,
//         color: color,
//         subText: missed
//             ? 'Missed • reminding every 1 min'
//             : 'Reminder active • every $_repeatInterval min',
//         //styleInformation: BigTextStyleInformation(body),
//         // Remove these three lines if you don't want the countdown in the header
//         usesChronometer: true,
//         chronometerCountDown: !missed,
//         when: dose.millisecondsSinceEpoch,
//         // timeoutAfter: missed
//         //     ? const Duration(hours: 1).inMilliseconds
//         //     : (timeout ?? const Duration(minutes: _countdownMinutes))
//         //           .inMilliseconds,
//         // timeoutAfter: missed
//         //     ? const Duration(minutes: 1).inMilliseconds
//         //     : (timeout ?? const Duration(minutes: _countdownMinutes))
//         //           .inMilliseconds,
//         timeoutAfter: sticky
//             ? null
//             : missed
//             ? const Duration(minutes: 1).inMilliseconds
//             : (timeout ?? const Duration(minutes: _countdownMinutes))
//                   .inMilliseconds,
//         category: AndroidNotificationCategory.reminder,
//         sound: const RawResourceAndroidNotificationSound('missed_checkin'),
//         audioAttributesUsage: AudioAttributesUsage.notification,
//         playSound: true,
//         enableVibration: true,
//         actions: const [
//           AndroidNotificationAction(
//             _actionLog,
//             'Log',
//             showsUserInterface: true,
//             cancelNotification: true,
//           ),
//           AndroidNotificationAction(
//             _actionSkip,
//             'Skip',
//             showsUserInterface: true,
//             cancelNotification: true,
//           ),
//         ],
//       ),
//       // iOS: const DarwinNotificationDetails(
//       //   presentAlert: true,
//       //   presentSound: true,
//       //
//       //   sound: 'missed_checkin.aiff',
//       //   categoryIdentifier: _iosCategory,
//       //   interruptionLevel: InterruptionLevel.timeSensitive,
//       // ),
//       iOS: DarwinNotificationDetails(
//         presentAlert: true,
//         presentSound: true,
//         sound: 'missed_checkin.aiff',
//         categoryIdentifier: _iosCategory,
//         threadIdentifier: medId == null ? 'dose' : 'dose_$medId',
//         subtitle: missed
//             ? '⏱ MISSED • Hold to Log or Skip'
//             : '⏱ Hold to Log or Skip',
//         // 'dose_actions'
//         interruptionLevel: InterruptionLevel.timeSensitive,
//       ),
//     );
//   }
//
//   Future<void> pruneTray() async {
//     await init();
//     final active = await _plugin.getActiveNotifications();
//
//     final missed = active.where((a) => a.title == 'Medication missed').toList()
//       ..sort((a, b) => (a.id ?? 0).compareTo(b.id ?? 0));
//
//     // remove all missed except the latest
//     for (final a in missed.take(missed.isEmpty ? 0 : missed.length - 1)) {
//       if (a.id != null) await _plugin.cancel(a.id!);
//     }
//
//     // once a missed one exists, the "due" ones are stale
//     if (missed.isNotEmpty) {
//       for (final a in active) {
//         final t = a.title ?? '';
//         if (t == 'Medication due' || t.startsWith('Medication due in')) {
//           if (a.id != null) await _plugin.cancel(a.id!);
//         }
//       }
//     }
//   }
//
//   Future<AndroidScheduleMode> _scheduleMode() async {
//     final android = _plugin
//         .resolvePlatformSpecificImplementation<
//           AndroidFlutterLocalNotificationsPlugin
//         >();
//     var canExact = await android?.canScheduleExactNotifications() ?? false;
//     if (!canExact) {
//       await android?.requestExactAlarmsPermission();
//       canExact = await android?.canScheduleExactNotifications() ?? false;
//     }
//     debugPrint('[DoseSync] canExact=$canExact');
//     return canExact
//         ? AndroidScheduleMode.exactAllowWhileIdle
//         : AndroidScheduleMode.inexactAllowWhileIdle;
//   }
//
//   // ---------- schedule ----------
//   Future<void> scheduleMedication({
//     required String medId,
//     required String name,
//     required String dosage,
//     required DateTime firstDoseUtc,
//     required String recurrence,
//     required List<int> daysOfWeek,
//   }) async {
//     await init();
//     await cancelMedication(medId);
//
//     final doses = _occurrences(
//       firstDoseUtc.toLocal(),
//       recurrence,
//       daysOfWeek,
//       _slots,
//     );
//     final now = DateTime.now();
//     final mode = await _scheduleMode();
//
//     for (var i = 0; i < doses.length; i++) {
//       final dose = doses[i];
//       if (!dose.isAfter(now)) continue;
//
//       final start = dose.subtract(const Duration(minutes: _countdownMinutes));
//       final timeText = DateFormat.jm().format(dose);
//       final label = dosage.isEmpty ? name : '$name $dosage';
//       //  final body = '$label\nScheduled for $timeText';
//       final body = Platform.isIOS
//           ? '$label\nScheduled for ${DateFormat.jm().format(dose)}\nPull down to Log or Skip'
//           : '$label\nScheduled for ${DateFormat.jm().format(dose)}';
//       if (!start.isAfter(now)) {
//         // Already inside the 15-minute window: show right away
//         await _plugin.show(
//           _id(medId, i),
//           'Medication due',
//           body,
//           _details(
//             dose,
//             body: body,
//             timeout: dose.difference(now),
//             medId: medId,
//           ),
//           payload: medId,
//         );
//       } else {
//         // Appears 15 minutes before the dose
//         await _plugin.zonedSchedule(
//           _id(medId, i),
//           'Medication due',
//           body,
//           tz.TZDateTime.from(start, tz.local),
//           _details(dose, body: body, medId: medId),
//           payload: medId,
//           androidScheduleMode: mode,
//           uiLocalNotificationDateInterpretation:
//               UILocalNotificationDateInterpretation.absoluteTime,
//         );
//       }
//
//       // Missed state: appears at the dose time (red on Android)
//       await _plugin.zonedSchedule(
//         _id(medId, 50 + i),
//         'Medication missed',
//         body,
//         //  tz.TZDateTime.from(dose, tz.local),
//         tz.TZDateTime.from(
//           dose.add(const Duration(minutes: _missedGraceMinutes)),
//           tz.local,
//         ),
//         _details(dose, body: body, missed: true, medId: medId),
//         payload: medId,
//         androidScheduleMode: mode,
//         uiLocalNotificationDateInterpretation:
//             UILocalNotificationDateInterpretation.absoluteTime,
//       );
//     }
//   }
//
//   /// Re-sync everything assigned to me (call on app start and when meds change)
//
//   // Future<void> syncMine(List<dynamic> myMeds) async {
//   //   await init();
//   //   for (final m in myMeds) {
//   //     final DateTime? next = m.nextDoseToday;
//   //     if (next == null) continue;
//   //     await scheduleMedication(
//   //       medId: m.id as String,
//   //       name: m.medicationName as String,
//   //       dosage: '${m.dosage}',
//   //       firstDoseUtc: next.toUtc(),
//   //       recurrence: 'once',
//   //       // unknown value: only this one dose is scheduled
//   //       daysOfWeek: const [],
//   //     );
//   //   }
//   //   final pending = await _plugin.pendingNotificationRequests();
//   //   debugPrint(
//   //     '[DoseSync] pending: ${pending.map((p) => '${p.id}:${p.title}').toList()}',
//   //   );
//   // }
//
//   // Future<void> cancelMedication(String medId) async {
//   //   for (var i = 0; i < _slots; i++) {
//   //     await _plugin.cancel(_id(medId, i));
//   //   }
//   // }
//   Future<void> cancelMedication(String medId) async {
//     await init();
//     final base = medId.hashCode.abs() % 100000;
//     final ids = <int>{};
//     for (final p in await _plugin.pendingNotificationRequests()) {
//       ids.add(p.id);
//     }
//     try {
//       for (final a in await _plugin.getActiveNotifications()) {
//         if (a.id != null) ids.add(a.id!);
//       }
//     } catch (_) {}
//
//     for (final id in ids) {
//       final isDue = id ~/ 100 == base; // _id(medId, slot), slot < 100
//       final isRepeat = (id - 10000000) ~/ 1000 == base; // _repeatId
//       if (isDue || isRepeat) await _plugin.cancel(id);
//     }
//   }
//
//   // ---------- push payload ----------
//   /// Call from FCM foreground and background handlers
//   Future<void> handleMessage(Map<String, dynamic> data) async {
//     final action = data['action'];
//     if (action != 'medication_assigned' && action != 'medication_countdown') {
//       return;
//     }
//
//     final medId = data['medication_id']?.toString();
//     final due = DateTime.tryParse('${data['scheduled_at']}');
//     if (medId == null || due == null) return;
//
//     final days = '${data['days_of_week'] ?? ''}'
//         .split(',')
//         .where((s) => s.isNotEmpty)
//         .map(int.parse)
//         .toList();
//
//     await scheduleMedication(
//       medId: medId,
//       name: '${data['medication_name'] ?? 'Medication'}',
//       dosage: '${data['dosage'] ?? ''}',
//       firstDoseUtc: due,
//       recurrence: '${data['recurrence'] ?? 'daily'}',
//       daysOfWeek: days,
//     );
//   }
//
//   // ---------- recurrence (local calendar math, safe across DST) ----------
//   List<DateTime> _occurrences(
//     DateTime first,
//     String recurrence,
//     List<int> days,
//     int count,
//   ) {
//     final out = <DateTime>[first];
//     var cur = first;
//
//     while (out.length < count) {
//       DateTime next;
//       switch (recurrence) {
//         case 'daily':
//           next = DateTime(
//             cur.year,
//             cur.month,
//             cur.day + 1,
//             cur.hour,
//             cur.minute,
//           );
//           break;
//         case 'every_other_day':
//           next = DateTime(
//             cur.year,
//             cur.month,
//             cur.day + 2,
//             cur.hour,
//             cur.minute,
//           );
//           break;
//         case 'weekly':
//           if (days.isEmpty) {
//             next = DateTime(
//               cur.year,
//               cur.month,
//               cur.day + 7,
//               cur.hour,
//               cur.minute,
//             );
//           } else {
//             final sorted = [...days]..sort();
//             final wd = cur.weekday % 7; // Sunday = 0
//             final nextDay = sorted.firstWhere(
//               (d) => d > wd,
//               orElse: () => sorted.first + 7,
//             );
//             next = DateTime(
//               cur.year,
//               cur.month,
//               cur.day + (nextDay - wd),
//               cur.hour,
//               cur.minute,
//             );
//           }
//           break;
//         case 'monthly':
//           next = DateTime(
//             cur.year,
//             cur.month + 1,
//             cur.day,
//             cur.hour,
//             cur.minute,
//           );
//           break;
//         default:
//           return out;
//       }
//       out.add(next);
//       cur = next;
//     }
//     return out;
//   }
// }
