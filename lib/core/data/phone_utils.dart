/// Helpers for keeping phone numbers consistent between `auth.users` (which
/// stores E.164, e.g. `+919876543210`) and the `profiles` table (where legacy
/// rows may only contain the local number, e.g. `9876543210`).
class PhoneNumberUtils {
  const PhoneNumberUtils._();

  static String digitsOnly(String value) => value.replaceAll(RegExp(r'\D'), '');

  static String withoutLeadingZero(String value) =>
      value.replaceFirst(RegExp(r'^0+'), '');

  /// Builds an E.164 number from a dial code (`+91`) and a local number.
  static String toE164(String dialCode, String raw) {
    final countryCode = digitsOnly(dialCode);
    final national = withoutLeadingZero(digitsOnly(raw));
    if (countryCode.isEmpty || national.isEmpty) return '';
    return '+$countryCode$national';
  }

  static bool isE164(String? value) {
    if (value == null) return false;
    return RegExp(r'^\+\d{7,15}$').hasMatch(value.trim());
  }

  /// True for a 7–15 digit number whether it carries the `+` or was stored as
  /// a bare country-code value (e.g. `918608886813`). Use together with
  /// `phoneConfirmedAt` when deciding whether a number is really verified —
  /// this only says the value *looks* like a phone number.
  static bool isUsablePhone(String? value) {
    if (value == null) return false;
    return RegExp(r'^\+?\d{7,15}$').hasMatch(value.trim());
  }

  /// All the shapes a phone number may have been stored as in
  /// `profiles.phone` before country codes were enforced.
  static List<String> lookupVariants({
    required String dialCode,
    required String national,
  }) {
    final countryCode = digitsOnly(dialCode);
    final local = withoutLeadingZero(digitsOnly(national));
    if (local.isEmpty) return const [];

    return <String>{
      '+$countryCode$local',
      if (countryCode.isNotEmpty) '$countryCode$local',
      local,
      '0$local',
    }.toList();
  }
}
