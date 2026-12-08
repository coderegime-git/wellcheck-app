class Constants {
  static const String iOSAppVersion = '1.0.13';
  static const String androidAppVersion = '1.0.13';
  static const kSupabaseUrl = String.fromEnvironment('SUPABASE_URL');
  static const kSupabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
  static const geminiApiKey = String.fromEnvironment('GEMINI_API_KEY');

  /// How long after a scheduled check-in time the app keeps showing the
  /// friendly "Time to check in!" card before calling the check-in missed and
  /// letting the family be alerted. Keep in sync with MISSED_GRACE_MINUTES in
  /// supabase/functions/checkin-reminder-cron/index.ts.
  static const Duration checkInGracePeriod = Duration(minutes: 5);
}
