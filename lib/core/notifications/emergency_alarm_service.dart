import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Continuous emergency alarm: loops the siren sound and pulses vibration
/// until [stop] is called.
///
/// A push notification only makes one short sound, which is not enough for an
/// emergency — every family member must keep hearing the alert until someone
/// acknowledges it. This service is what turns that single notification into
/// an incessant ring/buzz.
class EmergencyAlarmService {
  EmergencyAlarmService._();

  static final EmergencyAlarmService instance = EmergencyAlarmService._();

  /// Safety valve so a lost [stop] can never ring the phone forever.
  static const Duration maxRingDuration = Duration(minutes: 5);

  static const String _soundAsset = 'sos_sound.mp3';
  static const Duration _hapticInterval = Duration(milliseconds: 900);

  AudioPlayer? _player;
  Timer? _hapticTimer;
  Timer? _maxDurationTimer;
  bool _starting = false;

  bool get isRinging => _player != null;

  /// Start looping the siren and vibration. Safe to call repeatedly — a
  /// running alarm is not restarted.
  Future<void> start() async {
    if (_player != null || _starting) return;
    _starting = true;

    final player = AudioPlayer();
    try {
      await player.setReleaseMode(ReleaseMode.loop);
      // Alarm usage so it plays on the alarm stream (loud, and not silenced by
      // the ringer switch being off on Android).
      await player.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            isSpeakerphoneOn: true,
            audioMode: AndroidAudioMode.normal,
            stayAwake: true,
            contentType: AndroidContentType.sonification,
            usageType: AndroidUsageType.alarm,
            audioFocus: AndroidAudioFocus.gainTransient,
          ),
          iOS: AudioContextIOS(category: AVAudioSessionCategory.playback),
        ),
      );
      await player.play(AssetSource(_soundAsset));
      _player = player;

      HapticFeedback.heavyImpact();
      _hapticTimer = Timer.periodic(_hapticInterval, (_) {
        HapticFeedback.heavyImpact();
      });
      _maxDurationTimer = Timer(maxRingDuration, () {
        stop();
      });

      debugPrint('[EmergencyAlarm] ringing');
    } catch (e) {
      debugPrint('[EmergencyAlarm] failed to ring: $e');
      try {
        await player.dispose();
      } catch (_) {}
    } finally {
      _starting = false;
    }
  }

  /// Silence the siren and vibration. Safe to call when not ringing.
  Future<void> stop() async {
    _hapticTimer?.cancel();
    _hapticTimer = null;
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;

    final player = _player;
    _player = null;
    if (player == null) return;

    try {
      await player.stop();
      await player.dispose();
      debugPrint('[EmergencyAlarm] silenced');
    } catch (e) {
      debugPrint('[EmergencyAlarm] failed to stop: $e');
    }
  }
}
