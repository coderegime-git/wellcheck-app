import 'package:flutter_timezone/flutter_timezone.dart';

/// The device's IANA timezone identifier (e.g. "America/New_York"), stored on
/// `medications.timezone` so `medication-reminder-cron` can place each
/// `schedule_times` entry in the family's own zone and follow DST transitions.
///
/// Returns null when the platform cannot report a usable name; the cron then
/// falls back to inferring the offset from `scheduled_at`.
class DeviceTimezone {
  DeviceTimezone._();

  static String? _cached;

  static Future<String?> identifier() async {
    final cached = _cached;
    if (cached != null) return cached;

    try {
      final info = await FlutterTimezone.getLocalTimezone();
      final id = info.identifier.trim();
      // Only IANA-style names are meaningful; anything else (an empty string or
      // an "EST"-style abbreviation) is rejected so inference can handle it.
      if (id.isEmpty || id.contains(' ')) return null;
      _cached = id;
      return id;
    } catch (_) {
      return null;
    }
  }
}
