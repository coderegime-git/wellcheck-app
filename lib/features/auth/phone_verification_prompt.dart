import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/data/phone_utils.dart';
import '../../core/data/user_profile_provider.dart';
import '../../core/design/shield_theme.dart';

/// Asks users who installed the app before SMS verification existed to link
/// (or update) their phone number.
///
/// Call [maybePrompt] from the `initState` of every dashboard. It is a no-op
/// when the account already has a verified E.164 number on `auth.users`, or
/// when the prompt was already answered ("Later") for this app version.
///
/// The actual work happens in the existing normal flow: the user is pushed to
/// `/verify-contact?type=phone`, which requests a phone-change OTP on
/// `auth.users`, verifies it and syncs the E.164 number onto `profiles.phone`.
class PhoneVerificationPrompt {
  const PhoneVerificationPrompt._();

  /// Bump this to ask existing users again in a later release.
  static const String promptVersion = 'phone-verify-v1';

  static const Set<String> _exemptEmails = {
    'admin@wellcheck.com',
    'reviewer@wellcheck.com',
  };

  static bool _shownThisSession = false;
  static bool _dialogOpen = false;

  static String _prefsKey(String userId) => 'phone_verify_prompted_$userId';

  /// Shows the prompt once per session/version when the signed-in account has
  /// no verified phone number yet.
  static Future<void> maybePrompt(
    BuildContext context,
    WidgetRef ref, {
    String nextPath = '/dashboard',
  }) async {
    if (_shownThisSession || _dialogOpen) return;
    if (!context.mounted) return;

    final client = Supabase.instance.client;
    final user = client.auth.currentUser;
    if (user == null) return;
    if (_exemptEmails.contains((user.email ?? '').toLowerCase())) return;

    // A confirmed number from an SMS sign-in / verification already exists.
    // Presence of a phone string is not enough: an account can carry an
    // unconfirmed number that was never passed through the OTP flow, and it
    // may have been stored without the leading `+`.
    if (user.phoneConfirmedAt != null &&
        PhoneNumberUtils.isUsablePhone(user.phone)) {
      _shownThisSession = true;
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_prefsKey(user.id)) == promptVersion) {
      _shownThisSession = true;
      return;
    }

    // Number saved by an older build (may be a bare national number). Only
    // used to tell the user what we already have on file.
    String? existingPhone;
    try {
      final profile = await ref.read(currentUserProfileProvider.future);
      final stored = (profile?.phone ?? '').trim();
      if (stored.isNotEmpty) existingPhone = stored;
    } catch (e) {
      debugPrint('Phone verification prompt: profile lookup failed: $e');
    }

    if (!context.mounted) return;
    _shownThisSession = true;
    _dialogOpen = true;

    final action = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _promptDialog(dialogContext, existingPhone),
    );
    _dialogOpen = false;

    if (action != 'verify') {
      // Answered "Later" (or dismissed): stay quiet until the next version.
      await prefs.setString(_prefsKey(user.id), promptVersion);
      return;
    }

    if (!context.mounted) return;
    context.push('/verify-contact?type=phone&next=$nextPath');
  }

  static Widget _promptDialog(BuildContext context, String? existingPhone) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      icon: Container(
        height: 64,
        width: 64,
        decoration: BoxDecoration(
          color: ShieldColors.activeTeal.withValues(alpha: 0.12),
          shape: BoxShape.circle,
        ),
        child: const Icon(
          Icons.phone_iphone_rounded,
          size: 34,
          color: ShieldColors.activeTeal,
        ),
      ),
      title: const Text(
        'Verify your phone number',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold),
      ),
      content: Text(
        existingPhone == null
            ? 'We now use a text message code to secure your account and let '
                  'your family shield reach you.\n\nAdd your mobile number with '
                  'its country code and confirm the code we send you.'
            : 'We now use a text message code to secure your account.\n\nWe have '
                  '$existingPhone on file. Please confirm it (or update it) with '
                  'the code we send you.',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 14,
          height: 1.45,
          color: Colors.grey.shade700,
        ),
      ),
      actionsAlignment: MainAxisAlignment.center,
      actions: [
        // TextButton(
        //   onPressed: () => Navigator.pop(context, 'later'),
        //   child: const Text('Later', style: TextStyle(color: Colors.black54)),
        // ),
        ElevatedButton(
          onPressed: () => Navigator.pop(context, 'verify'),
          style: ElevatedButton.styleFrom(
            backgroundColor: ShieldColors.activeTeal,
            foregroundColor: Colors.white,
          ),
          child: const Text('Verify Now'),
        ),
      ],
    );
  }
}

/// Convenience wrapper for dashboards.
///
/// ```dart
/// WidgetsBinding.instance.addPostFrameCallback((_) {
///   if (mounted) askForPhoneVerification(context, ref);
/// });
/// ```
void askForPhoneVerification(BuildContext context, WidgetRef ref) {
  PhoneVerificationPrompt.maybePrompt(context, ref);
}
