import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Decides when to show the native store rating sheet.
///
/// Plan:
/// - Never on launch or during sign-up; ask right after the 3rd successful
///   check-in (or after joining a family with a code).
/// - Never after an error, missed check-in alert, or SOS.
/// - At most one prompt every 30 days (iOS itself caps the sheet at three
///   presentations per 365 days).
/// - Any failure is swallowed so rating never gets in the way of check-in.
class AppRatingService {
  AppRatingService._();

  static const _firstOpenKey = 'app_rating_first_open_ms';
  static const _checkInCountKey = 'app_rating_checkin_count';
  static const _lastPromptKey = 'app_rating_last_prompt_ms';

  static const int _minCheckInsBeforePrompt = 3;
  static const Duration _cooldown = Duration(days: 30);
  static const Duration _settleDelay = Duration(milliseconds: 600);

  static bool _promptInFlight = false;

  /// Records the first launch time. Called on app start only.
  static Future<void> recordFirstOpen() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getInt(_firstOpenKey) == null) {
        await prefs.setInt(
          _firstOpenKey,
          DateTime.now().millisecondsSinceEpoch,
        );
      }
    } catch (e) {
      debugPrint('[AppRating] recordFirstOpen failed: $e');
    }
  }

  /// Call after a check-in has been saved successfully.
  static Future<void> onSuccessfulCheckIn() async {
    if (_promptInFlight) return;
    _promptInFlight = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final count = (prefs.getInt(_checkInCountKey) ?? 0) + 1;
      await prefs.setInt(_checkInCountKey, count);

      if (count < _minCheckInsBeforePrompt) return;

      await _maybePrompt(prefs);
    } catch (e) {
      debugPrint('[AppRating] prompt skipped: $e');
    } finally {
      _promptInFlight = false;
    }
  }

  /// Call after a family member successfully joins with a code.
  static Future<void> onFamilyMemberJoined() async {
    if (_promptInFlight) return;
    _promptInFlight = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await _maybePrompt(prefs);
    } catch (e) {
      debugPrint('[AppRating] prompt skipped: $e');
    } finally {
      _promptInFlight = false;
    }
  }

  static Future<void> _maybePrompt(SharedPreferences prefs) async {
    final now = DateTime.now();
    final lastPromptMs = prefs.getInt(_lastPromptKey);
    if (lastPromptMs != null &&
        now.difference(DateTime.fromMillisecondsSinceEpoch(lastPromptMs)) <
            _cooldown) {
      return;
    }

    if (!Platform.isIOS && !Platform.isAndroid) return;

    final review = InAppReview.instance;
    if (!await review.isAvailable()) return;

    // Mark before presenting so a second quick check-in cannot stack requests.
    await prefs.setInt(_lastPromptKey, now.millisecondsSinceEpoch);

    // Let the confirmation close/settle before the system sheet.
    await Future.delayed(_settleDelay);
    await review.requestReview();
  }
}
