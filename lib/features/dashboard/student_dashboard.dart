import 'dart:async';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:well_check_v3/config/constants.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/core/data/safety_repository.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';
import 'package:well_check_v3/core/data/tools_repository.dart';
import 'package:well_check_v3/features/profile/profile_settings_view.dart';
import 'package:well_check_v3/features/messaging/family_chat_screen.dart';
import 'package:well_check_v3/features/dashboard/widgets/command_center_sheet.dart';
import 'package:well_check_v3/features/dashboard/widgets/check_in_success.dart';
import 'package:well_check_v3/features/dashboard/widgets/pending_actions_card.dart';
import 'package:well_check_v3/features/safety/widgets/emergency_alarm_card.dart';
import 'package:geolocator/geolocator.dart';

import '../../core/data/medication_provider.dart';
import '../../core/data/resilient_stream.dart';
import '../../core/notifications/push_notification_service.dart';
import '../../main.dart';
import '../../services/dose_live_activity_service.dart';
import '../../services/dose_logging_service.dart';
import '../../services/dose_notification_service.dart';
import '../../services/life360_location_service.dart';
import '../auth/phone_verification_prompt.dart';
import '../safety/services/location_service.dart';
import '../safety/services/pulse_service.dart';
import 'leader_dashboard.dart';

class StudentDashboard extends ConsumerStatefulWidget {
  const StudentDashboard({super.key});

  @override
  ConsumerState<StudentDashboard> createState() => _StudentDashboardState();
}

class _StudentDashboardState extends ConsumerState<StudentDashboard> {
  bool _sosCountdownActive = false;
  int _sosCountdown = 3;
  Timer? _sosTimer;
  Stream<List<Map<String, dynamic>>>? _safeZonesStream;
  Stream<List<Map<String, dynamic>>>? _activeMembersStream;
  bool isLoad = true;
  bool emergencyLoad = false;
  bool isCheckIn = false;

  // Per-medication in-flight tracking: logging one dose must not block the
  // other medications while its notification/push work finishes.
  final Set<String> _loggingMedicationIds = <String>{};

  bool _isLoggingMed(String medId) => _loggingMedicationIds.contains(medId);
  late Stream<List<Map<String, dynamic>>> _missedStream;
  String? _schedulesKey;
  Stream<List<Map<String, dynamic>>>? _schedulesStream;

  // The server only flags a check-in as missed ~1 minute after it is due.
  // _localDue remembers the occurrence whose countdown already ran out so the
  // missed card can be shown immediately; _acknowledgedDue keeps that same
  // occurrence from re-opening the card after the user tapped I'M OKAY.
  DateTime? _localDue;
  DateTime? _acknowledgedDue;
  Timer? _dueTimer;
  DateTime? _dueTimerTarget;

  // Rebuilds once the grace window after a due check-in ends, so the friendly
  // nudge turns into the missed card without waiting for the server row.
  Timer? _graceTimer;
  Map<String, dynamic>? missedCheckIn;
  // The missed row the user just resolved with I NEED HELP. Hiding it locally
  // clears the card the moment SOS fires instead of waiting for the round trip
  // that acknowledges the row and refreshes the stream.
  String? _dismissedMissedId;
  bool imOkayLoad = false;
  final notesController = TextEditingController();
  final notesFocus = FocusNode();

  //late final Life360LocationService locationService;
  String? _zonesKey;
  Stream<List<Map<String, dynamic>>>? _zonesStream;

  // Avatar cache-buster is stamped once per avatar URL instead of on every
  // build, otherwise any rebuild (e.g. after logging a dose) changes the URL,
  // forces a fresh download and the header photo flashes.
  String? _avatarSourceUrl;
  String? _avatarDisplayUrl;

  String? _stampedAvatar(String? url) {
    if (url == null || url.isEmpty) return null;
    if (url != _avatarSourceUrl) {
      _avatarSourceUrl = url;
      _avatarDisplayUrl = '$url?t=${DateTime.now().millisecondsSinceEpoch}';
    }
    return _avatarDisplayUrl;
  }

  /// Fires once when the next check-in countdown reaches 00:00 so the missed
  /// state appears right away instead of waiting for the server status change.
  void _armDueTimer(DateTime nextCheckin) {
    if (_localDue == nextCheckin ||
        _acknowledgedDue == nextCheckin ||
        _dueTimerTarget == nextCheckin) {
      return;
    }
    _dueTimer?.cancel();
    _dueTimerTarget = nextCheckin;
    final remaining = nextCheckin.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      // A setState during build is not allowed; wait for the frame to finish.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _markDue(nextCheckin);
      });
      return;
    }
    _dueTimer = Timer(remaining, () => _markDue(nextCheckin));
  }

  void _markDue(DateTime nextCheckin) {
    if (!mounted || _acknowledgedDue == nextCheckin) return;
    setState(() {
      _localDue = nextCheckin;
      _dueTimer = null;
      _dueTimerTarget = null;
    });
    _armGraceTimer(nextCheckin);
  }

  /// True while the check-in is past its time but still inside the grace
  /// window, where we nudge instead of calling it missed.
  bool get _inGracePeriod {
    final due = _localDue;
    if (due == null) return false;
    return DateTime.now().isBefore(due.add(Constants.checkInGracePeriod));
  }

  void _armGraceTimer(DateTime due) {
    _graceTimer?.cancel();
    final remaining = due
        .add(Constants.checkInGracePeriod)
        .difference(DateTime.now());
    if (remaining <= Duration.zero) return;
    _graceTimer = Timer(remaining, () {
      if (!mounted) return;
      // Only a rebuild: _inGracePeriod is derived from _localDue, so the build
      // now falls through to the missed card.
      setState(() {});
    });
  }

  /// Completes the due check-in from the grace card, without leaving the
  /// dashboard, then resolves the schedule so the card clears.
  Future<void> _graceCheckIn() async {
    if (isCheckIn) return;
    setState(() => isCheckIn = true);
    double lat = 0.0;
    double lng = 0.0;
    try {
      final profile = await ref.read(currentUserProfileProvider.future);
      if (profile == null) return;
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.medium,
          ),
          timeLimit: const Duration(seconds: 8),
        );
        lat = pos.latitude;
        lng = pos.longitude;
      } catch (_) {}
      await ref
          .read(safetyRepositoryProvider)
          .submitPulse(
            familyId: profile.familyId,
            latitude: lat,
            longitude: lng,
            batteryLevel: 100,
            type: 'check_in',
          );
      await Supabase.instance.client.from('check_ins').insert({
        'family_id': profile.familyId,
        'user_id': profile.userId,
        'latitude': lat,
        'longitude': lng,
        'status_message': 'Scheduled check-in completed',
      });
      await _resolveDueSchedules(profile.userId);
      _missedStream = streamMissedCheckIns(profile.userId);

      if (!mounted) return;
      setState(() {
        _acknowledgedDue = _localDue;
        _localDue = null;
        _graceTimer?.cancel();
      });
      showCheckInSuccess(context);
      ref.invalidate(safetyRepositoryProvider);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Check-in failed: $e')));
    } finally {
      if (mounted) setState(() => isCheckIn = false);
    }
  }

  /// Shown from the scheduled time until the grace window runs out. The harsh
  /// "missed" wording only appears after the grace period, which is also when
  /// the cron alerts the family.
  Widget _timeToCheckInCard() {
    return Container(
      margin: const EdgeInsets.only(bottom: 16, right: 6, left: 6, top: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: ShieldColors.tealWash,
            ),
            child: const Icon(
              Icons.alarm,
              color: ShieldColors.activeTeal,
              size: 46,
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            'Time to check in!',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 30,
              height: 1.2,
              fontWeight: FontWeight.w800,
              color: ShieldColors.activeTeal,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Tap below to let your family know you are okay. This is only '
            'marked as missed after ${Constants.checkInGracePeriod.inMinutes} '
            'minutes.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 15,
              height: 1.35,
              color: Colors.grey.shade700,
            ),
          ),
          const SizedBox(height: 20),
          GestureDetector(
            onTap: isCheckIn ? null : () => _graceCheckIn(),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              decoration: BoxDecoration(
                color: ShieldColors.activeTeal,
                borderRadius: BorderRadius.circular(16),
              ),
              child: isCheckIn
                  ? const Center(
                      child: CircularProgressIndicator(color: Colors.white),
                    )
                  : const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.check_circle_outline,
                          size: 30,
                          color: Colors.white,
                        ),
                        SizedBox(width: 12),
                        Text(
                          'CHECK IN NOW',
                          style: TextStyle(
                            fontSize: 24,
                            letterSpacing: 0.8,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Stream<List<Map<String, dynamic>>> _getZonesStream(
    String familyId,
    String userId,
  ) {
    final toolsRepo = ref.watch(toolsRepositoryProvider);

    final key = '$familyId|$userId';
    if (_zonesKey != key) {
      _zonesKey = key;
      _zonesStream = toolsRepo.streamAssignedSafeZones(familyId, userId);
    }
    return _zonesStream!;
  }

  @override
  void initState() {
    initializeFCM();
    // locationService = Life360LocationService(Supabase.instance.client);
    // locationService.startSharingMyLocation();
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) askForPhoneVerification(context, ref);
    });
  }

  @override
  void dispose() {
    // locationService.dispose();
    _sosTimer?.cancel();
    _dueTimer?.cancel();
    _graceTimer?.cancel();
    super.dispose();
  }

  // Future<void> _imOkayPressed() async {
  //   try {
  //     setState(() {
  //       imOkayLoad = true;
  //     });
  //     final profile = await ref.read(currentUserProfileProvider.future);
  //
  //     if (missedCheckIn == null) return;
  //     if (profile == null) return;
  //     double lat = 0.0;
  //     double lng = 0.0;
  //     bool gpsSuccess = false;
  //
  //     try {
  //       bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
  //       if (serviceEnabled) {
  //         LocationPermission permission = await Geolocator.checkPermission();
  //         if (permission == LocationPermission.denied) {
  //           permission = await Geolocator.requestPermission();
  //         }
  //         if (permission == LocationPermission.deniedForever) {
  //           setState(() {
  //             imOkayLoad = false;
  //           });
  //           throw Exception(
  //             'Location permissions are permanently denied, we cannot request permissions. Please enable in Settings.',
  //           );
  //         }
  //
  //         if (permission == LocationPermission.whileInUse ||
  //             permission == LocationPermission.always) {
  //           // First attempt: High accuracy, short timeout
  //           try {
  //             final position = await Geolocator.getCurrentPosition(
  //               locationSettings: const LocationSettings(
  //                 accuracy: LocationAccuracy.high,
  //               ),
  //               timeLimit: const Duration(seconds: 5),
  //             );
  //             lat = position.latitude;
  //             lng = position.longitude;
  //             gpsSuccess = true;
  //           } catch (_) {
  //             setState(() {
  //               imOkayLoad = false;
  //             });
  //             // Fallback 1: Low accuracy (Cell tower/Wi-Fi), very fast
  //             try {
  //               final position = await Geolocator.getCurrentPosition(
  //                 locationSettings: const LocationSettings(
  //                   accuracy: LocationAccuracy.low,
  //                 ),
  //                 timeLimit: const Duration(seconds: 4),
  //               );
  //               lat = position.latitude;
  //               lng = position.longitude;
  //               gpsSuccess = true;
  //             } catch (_) {
  //               setState(() {
  //                 imOkayLoad = false;
  //               });
  //               // Fallback 2: Last known position
  //               final lastPos = await Geolocator.getLastKnownPosition();
  //               if (lastPos != null) {
  //                 lat = lastPos.latitude;
  //                 lng = lastPos.longitude;
  //                 gpsSuccess = true;
  //               }
  //             }
  //           }
  //         }
  //       } else {
  //         setState(() {
  //           imOkayLoad = false;
  //         });
  //         await Geolocator.openLocationSettings();
  //         throw Exception('GPS Location Services are disabled on this device.');
  //       }
  //     } catch (e) {
  //       setState(() {
  //         imOkayLoad = false;
  //       });
  //       if (e is Exception && e.toString().contains('permanently denied') ||
  //           e.toString().contains('disabled')) {
  //         rethrow;
  //       }
  //     }
  //     await Supabase.instance.client.from('check_ins').insert({
  //       'family_id': profile.familyId,
  //       'user_id': profile.userId,
  //       'latitude': lat,
  //       'longitude': lng,
  //       'status_message': "Manual check-in",
  //     });
  //     await logWellEvent(Supabase.instance.client,{
  //       'family_id': missedCheckIn!['family_id'],
  //       'user_id': profile.userId,
  //       'user_name': profile.fullName,
  //       'event_type': 'missed_checkin_acknowledged',
  //       'title': 'Missed Check-In Acknowledged',
  //       'description': notesController.text.trim().isEmpty
  //           ? 'User confirmed they are OK after missing a scheduled check-in.'
  //           : notesController.text.trim(),
  //     });
  //
  //     await Supabase.instance.client
  //         .from('check_ins')
  //         .update({'acknowledged': true})
  //         .eq('user_id', profile.userId)
  //         .eq('status_message', 'Missed check-in')
  //         .eq('acknowledged', false);
  //     await _resolveDueSchedules(profile.userId);
  //     if (!mounted) return;
  //
  //     setState(() {
  //       missedCheckIn = null;
  //       notesController.clear();
  //       imOkayLoad = false;
  //     });
  //
  //     ScaffoldMessenger.of(context).showSnackBar(
  //       const SnackBar(content: Text('Check-in acknowledged successfully')),
  //     );
  //   } catch (e) {
  //     debugPrint('Acknowledge missed check-in error: $e');
  //
  //     if (!mounted) return;
  //
  //     ScaffoldMessenger.of(
  //       context,
  //     ).showSnackBar(SnackBar(content: Text('Failed: $e')));
  //   }
  // }
  Future<void> _imOkayPressed() async {
    try {
      setState(() {
        imOkayLoad = true;
      });
      final profile = await ref.read(currentUserProfileProvider.future);

      if (profile == null) return;
      // The missed card can open before the server writes the missed row, so
      // fall back to the profile when no row exists yet.
      final familyId =
          missedCheckIn?['family_id'] as String? ?? profile.familyId;
      double lat = 0.0;
      double lng = 0.0;
      bool gpsSuccess = false;

      try {
        bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
        if (serviceEnabled) {
          LocationPermission permission = await Geolocator.checkPermission();
          if (permission == LocationPermission.denied) {
            permission = await Geolocator.requestPermission();
          }
          if (permission == LocationPermission.deniedForever) {
            setState(() {
              imOkayLoad = false;
            });
            throw Exception(
              'Location permissions are permanently denied, we cannot request permissions. Please enable in Settings.',
            );
          }

          if (permission == LocationPermission.whileInUse ||
              permission == LocationPermission.always) {
            // First attempt: High accuracy, short timeout
            try {
              final position = await Geolocator.getCurrentPosition(
                locationSettings: const LocationSettings(
                  accuracy: LocationAccuracy.high,
                ),
                timeLimit: const Duration(seconds: 5),
              );
              lat = position.latitude;
              lng = position.longitude;
              gpsSuccess = true;
            } catch (_) {
              setState(() {
                imOkayLoad = false;
              });
              // Fallback 1: Low accuracy (Cell tower/Wi-Fi), very fast
              try {
                final position = await Geolocator.getCurrentPosition(
                  locationSettings: const LocationSettings(
                    accuracy: LocationAccuracy.low,
                  ),
                  timeLimit: const Duration(seconds: 4),
                );
                lat = position.latitude;
                lng = position.longitude;
                gpsSuccess = true;
              } catch (_) {
                setState(() {
                  imOkayLoad = false;
                });
                // Fallback 2: Last known position
                final lastPos = await Geolocator.getLastKnownPosition();
                if (lastPos != null) {
                  lat = lastPos.latitude;
                  lng = lastPos.longitude;
                  gpsSuccess = true;
                }
              }
            }
          }
        } else {
          setState(() {
            imOkayLoad = false;
          });
          await Geolocator.openLocationSettings();
          throw Exception('GPS Location Services are disabled on this device.');
        }
      } catch (e) {
        setState(() {
          imOkayLoad = false;
        });
        if (e is Exception && e.toString().contains('permanently denied') ||
            e.toString().contains('disabled')) {
          rethrow;
        }
      }
      await logWellEvent(Supabase.instance.client, {
        'family_id': familyId,
        'user_id': profile.userId,
        'user_name': profile.fullName,
        'event_type': 'missed_checkin_acknowledged',
        'title': 'Missed Check-In Acknowledged',
        'description': notesController.text.trim().isEmpty
            ? 'User confirmed they are OK after missing a scheduled check-in.'
            : notesController.text.trim(),
      });
      await _resolveDueSchedules(profile.userId);
      await Supabase.instance.client
          .from('check_ins')
          .update({'acknowledged': true})
          .eq('user_id', profile.userId)
          .eq('status_message', 'Missed check-in')
          .eq('acknowledged', false);
      await Supabase.instance.client.from('check_ins').insert({
        'family_id': profile.familyId,
        'user_id': profile.userId,
        'latitude': lat,
        'longitude': lng,
        'status_message': "Manual check-in",
      });
      _missedStream = streamMissedCheckIns(profile.userId);

      if (!mounted) return;

      setState(() {
        _acknowledgedDue = _localDue;
        _localDue = null;
        _graceTimer?.cancel();
        missedCheckIn = null;
        notesController.clear();
        imOkayLoad = false;
      });

      showCheckInSuccess(context);
    } catch (e) {
      debugPrint('Acknowledge missed check-in error: $e');

      if (!mounted) return;

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed: $e')));
    } finally {
      int level =
          100; // Safe default for simulators and aggressive background iOS policies
      try {
        final battery = Battery();
        level = await battery.batteryLevel;
      } catch (e) {
        debugPrint(
          'Battery info not available over isolate, using default: $e',
        );
      }

      final defaultMsg = "Checked in from Current Location.";

      bool gpsSuccess = false;
      double lat = 0.0;
      double lng = 0.0;

      try {
        bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
        if (serviceEnabled) {
          LocationPermission permission = await Geolocator.checkPermission();
          if (permission == LocationPermission.denied) {
            permission = await Geolocator.requestPermission();
          }
          if (permission == LocationPermission.deniedForever) {
            throw Exception(
              'Location permissions are permanently denied, we cannot request permissions. Please enable in Settings.',
            );
          }

          if (permission == LocationPermission.whileInUse ||
              permission == LocationPermission.always) {
            // First attempt: High accuracy, short timeout
            try {
              final position = await Geolocator.getCurrentPosition(
                locationSettings: const LocationSettings(
                  accuracy: LocationAccuracy.high,
                ),
                timeLimit: const Duration(seconds: 5),
              );
              lat = position.latitude;
              lng = position.longitude;
              gpsSuccess = true;
            } catch (_) {
              // Fallback 1: Low accuracy (Cell tower/Wi-Fi), very fast
              try {
                final position = await Geolocator.getCurrentPosition(
                  locationSettings: const LocationSettings(
                    accuracy: LocationAccuracy.low,
                  ),
                  timeLimit: const Duration(seconds: 4),
                );
                lat = position.latitude;
                lng = position.longitude;
                gpsSuccess = true;
              } catch (_) {
                // Fallback 2: Last known position
                final lastPos = await Geolocator.getLastKnownPosition();
                if (lastPos != null) {
                  lat = lastPos.latitude;
                  lng = lastPos.longitude;
                  gpsSuccess = true;
                }
              }
            }
          }
        } else {
          await Geolocator.openLocationSettings();
          throw Exception('GPS Location Services are disabled on this device.');
        }
      } catch (e) {
        if (e is Exception && e.toString().contains('permanently denied') ||
            e.toString().contains('disabled')) {
          rethrow;
        }
      }
      final profile = await ref.read(currentUserProfileProvider.future);
      if (profile == null) throw Exception('No profile');
      final members = await Supabase.instance.client
          .from('family_members')
          .select('user_id, role')
          .eq('family_id', profile.familyId);
      final response =
          await Supabase.instance.client.from('live_locations').upsert({
            'user_id': profile.userId,
            'family_id': profile.familyId,
            'user_name': profile.fullName,
            'latitude': lat,
            'longitude': lng,
            'battery_level': level,
            'role': profile.role,
            'updated_at': DateTime.now().toIso8601String(),
          }, onConflict: 'user_id').select();
      for (final m in members) {
        final targetUserId = m['user_id'];
        if (targetUserId == profile.userId ||
            (m['role'] != "leader" && m['role'] != "monitor")) {
          continue;
        }
        try {
          await Supabase.instance.client.functions.invoke(
            'push-router',
            body: {
              "target_user_id": targetUserId,
              "title": "Check-In",
              "body": "${profile.fullName ?? 'Someone'}: Checked in just now",
              "action": "check_in",
            },
          );
        } catch (e) {}
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final safetyRepo = ref.invalidate(safetyRepositoryProvider);
  }

  // void initializeFCM() async {
  //   await PushNotificationService.initialize();
  //   final profile = await ref.read(currentUserProfileProvider.future);
  //   if (profile == null) return;
  //   _missedStream = streamMissedCheckIns(profile.userId);
  //   if (!mounted) return;
  //   setState(() {
  //     isLoad = false;
  //   });
  //   WidgetsBinding.instance.addPostFrameCallback((_) async {
  //     final granted = await LocationService.requestLocationPermissions(context);
  //     if (!granted) {
  //       // Optionally show a snackbar/dialog explaining why it's needed
  //       if (mounted) {
  //         ScaffoldMessenger.of(context).showSnackBar(
  //           const SnackBar(
  //             content: Text(
  //               'Location access is required for your safety. Please enable it in Settings.',
  //             ),
  //             duration: Duration(seconds: 4),
  //           ),
  //         );
  //       }
  //     }
  //     final profile = await ref.read(currentUserProfileProvider.future);
  //     if (profile == null) return;
  //     print("asas");
  //     await PulseService().broadcastPulse(profile.userId);
  //   });
  // }
  void initializeFCM() async {
    await PushNotificationService.initialize();

    if (!mounted) return;

    final profile = await ref.read(currentUserProfileProvider.future);

    if (!mounted) return;

    if (profile == null) return;
    await stopWellCheckService();

    await initializeBackgroundService();
    await startWellCheckService();
    _missedStream = streamMissedCheckIns(profile.userId);

    if (!mounted) return;

    setState(() {
      isLoad = false;
    });

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;

      final granted = await LocationService.checkLocationPermissions(context);
      if (!granted) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text(
                'Location access is required for your safety.',
              ),
              duration: const Duration(seconds: 4),
              action: SnackBarAction(
                label: 'Enable',
                onPressed: () async {
                  await LocationService.requestSettingsRedirect(
                    context,
                    title: 'Location Permission Required',
                    steps: [
                      'Tap "Open Settings" below',
                      'Select "Location"',
                      'Choose an option',
                    ],
                  );
                },
              ),
            ),
          );
        }
      }

      if (!mounted) return;

      final profile = await ref.read(currentUserProfileProvider.future);

      if (!mounted) return;

      if (profile == null) return;
      final meds = ref.read(familyMedicationsProvider).value;
      if (profile == null || meds == null) return;
      _syncDoseReminders(meds, profile.userId);
      await PulseService().broadcastPulse(profile.userId);
      //await PulseService.initializeBackgroundService();
    });
  }

  Future<void> _syncChain = Future.value();

  // Future<void> _syncDoseReminders(List meds, String userId) async {
  //   final mine = meds
  //       .where((m) => m.isActive && m.assignedTo == userId)
  //       .toList();
  //   await DoseNotificationService.instance.syncMine(
  //     mine,
  //   ); // Android countdown + iOS T-15 alert
  //   await DoseLiveActivityService.instance.sync(mine); // iOS Live Activity
  // }
  Future<void> _syncDoseReminders(List meds, String userId) {
    final mine = meds
        .where((m) => m.isActive && m.assignedTo == userId)
        .toList();
    _syncChain = _syncChain.then((_) async {
      try {
        await DoseNotificationService.instance.syncMine(mine);
        await DoseLiveActivityService.instance.sync(mine);
      } catch (e) {
        debugPrint('[DoseSync] failed: $e');
      }
    });
    return _syncChain;
  }

  // void _startSosCountdown() {
  //   if (_sosCountdownActive) {
  //     _sosTimer?.cancel();
  //     setState(() {
  //       _sosCountdownActive = false;
  //       _sosCountdown = 3;
  //     });
  //     return;
  //   }
  //
  //   setState(() {
  //     _sosCountdownActive = true;
  //     _sosCountdown = 3;
  //   });
  //
  //   _sosTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
  //     HapticFeedback.heavyImpact();
  //
  //     if (_sosCountdown <= 1) {
  //       timer.cancel();
  //       try {
  //         final profile = await ref.read(currentUserProfileProvider.future);
  //         if (profile == null) {
  //           debugPrint(
  //             '[SOS] Profile is null — user has no family_members row',
  //           );
  //           if (mounted) {
  //             setState(() {
  //               _sosCountdownActive = false;
  //               _sosCountdown = 3;
  //             });
  //             ScaffoldMessenger.of(context).showSnackBar(
  //               const SnackBar(
  //                 content: Text(
  //                   '⚠️ SOS FAILED: No family profile found. Please re-join a family first.',
  //                 ),
  //                 backgroundColor: Colors.orange,
  //                 duration: Duration(seconds: 5),
  //               ),
  //             );
  //           }
  //           return;
  //         }
  //
  //         await ref
  //             .read(safetyRepositoryProvider)
  //             .triggerSiren(
  //           profile.familyId,
  //           'Minor pressed Emergency SOS (5s countdown completed)',
  //         );
  //
  //         if (mounted) {
  //           setState(() {
  //             _sosCountdownActive = false;
  //             _sosCountdown = 3;
  //           });
  //           ScaffoldMessenger.of(context).showSnackBar(
  //             const SnackBar(
  //               content: Text('🚨 EMERGENCY ALERT SENT!'),
  //               backgroundColor: ShieldColors.urgentRed,
  //               duration: Duration(seconds: 5),
  //             ),
  //           );
  //         }
  //       } catch (e) {
  //         debugPrint('[SOS] triggerSiren failed: $e');
  //         if (mounted) {
  //           setState(() {
  //             _sosCountdownActive = false;
  //             _sosCountdown = 3;
  //           });
  //           ScaffoldMessenger.of(context).showSnackBar(
  //             SnackBar(
  //               content: Text('⚠️ SOS FAILED: $e'),
  //               backgroundColor: Colors.orange,
  //               duration: const Duration(seconds: 5),
  //             ),
  //           );
  //         }
  //       }
  //     } else {
  //       if (mounted) setState(() => _sosCountdown--);
  //     }
  //   });
  // }
  void _startSosCountdown() async {
    // if (emergencyLoad) return;

    if (_sosCountdownActive) {
      _sosTimer?.cancel();
      setState(() {
        _sosCountdownActive = false;
        _sosCountdown = 3;
      });
      return;
    }

    setState(() {
      emergencyLoad = true;
      _sosCountdownActive = true;
      _sosCountdown = 3;
    });

    _sosTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      HapticFeedback.heavyImpact();

      if (_sosCountdown <= 1) {
        timer.cancel();
        // Reset the button the instant the countdown ends so it never appears
        // frozen on "1" or "TRIGGERING..." while the alert is sent.
        if (mounted) {
          setState(() {
            _sosCountdownActive = false;
            _sosCountdown = 3;
          });
        }
        try {
          final profile = await ref.read(currentUserProfileProvider.future);
          if (profile == null) {
            debugPrint(
              '[SOS] Profile is null — user has no family_members row',
            );
            if (mounted) {
              setState(() {
                emergencyLoad = false;

                _sosCountdownActive = false;
                _sosCountdown = 3;
              });
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    '⚠️ SOS FAILED: No family profile found. Please re-join a family first.',
                  ),
                  backgroundColor: Colors.orange,
                  duration: Duration(seconds: 5),
                ),
              );
            }
            return;
          }

          await ref
              .read(safetyRepositoryProvider)
              .triggerSiren(
                profile.familyId,
                notesController.text.isEmpty
                    ? 'Student manually initiated an emergency state'
                    : notesController.text.trim(),
              );

          if (mounted) {
            setState(() {
              emergencyLoad = false;

              _sosCountdownActive = false;
              _sosCountdown = 3;
              // Triggering SOS resolves the due check-in too, so the missed
              // card must not stay behind the emergency card.
              _acknowledgedDue = _localDue;
              _localDue = null;
              _graceTimer?.cancel();
              _dismissedMissedId = missedCheckIn?['id'] as String?;
              missedCheckIn = null;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('🚨 EMERGENCY ALERT SENT!'),
                backgroundColor: ShieldColors.urgentRed,
                duration: Duration(seconds: 5),
              ),
            );
          }
          unawaited(() async {
            try {
              // No `.eq('acknowledged', false)` here: rows written without the
              // flag carry NULL, which that filter never matches, so the missed
              // card would never clear after SOS.
              await Supabase.instance.client
                  .from('check_ins')
                  .update({'acknowledged': true})
                  .eq('user_id', profile.userId)
                  .inFilter('status_message', const [
                    'Missed check-in',
                    'Emergency escalation - repeated no-check-in alert',
                  ]);

              // Resolve the overdue schedule too, otherwise it stays due and
              // the missed row is written again (re-opening the card).
              await _resolveDueSchedules(profile.userId);

              if (mounted) {
                setState(() {
                  _missedStream = streamMissedCheckIns(profile.userId);
                });
              }

              final members = await Supabase.instance.client
                  .from('family_members')
                  .select('user_id')
                  .eq('family_id', profile.familyId);

              for (final m in members) {
                final targetUserId = m['user_id'];

                if (targetUserId == profile.userId) continue;

                try {
                  await Supabase.instance.client.functions.invoke(
                    'push-router',
                    body: {
                      "target_user_id": targetUserId,
                      "title": "Emergency Alert",
                      "body": "${profile.fullName} triggered an emergency alert",
                      "action": "emergency",
                      "sound": "sos_sound",
                    },
                  );
                } catch (e) {
                  debugPrint("Push failed: $e");
                }
              }
            } catch (e) {
              debugPrint('Push background failed: $e');
            }
          }());
        } catch (e) {
          debugPrint('[SOS] triggerSiren failed: $e');
          if (mounted) {
            setState(() {
              emergencyLoad = false;

              _sosCountdownActive = false;
              _sosCountdown = 3;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('⚠️ SOS FAILED: $e'),
                backgroundColor: Colors.orange,
                duration: const Duration(seconds: 5),
              ),
            );
          }
        }
      } else {
        if (mounted) setState(() => _sosCountdown--);
      }
    });
  }

  Future<void> _logAsNeededDose(
    Medication med,
    dynamic profile,
    DateTime now,
    int batteryLevel,
  ) async {
    final supabase = Supabase.instance.client;

    final loggedLabel = DateFormat('d MMM yyyy, h:mm a').format(now.toLocal());
    final dosageSuffix = med.dosage.isEmpty ? '' : ' (${med.dosage})';

    await logWellEvent(supabase, {
      'family_id': profile.familyId,
      'user_id': profile.userId,
      'user_name': profile.fullName,
      'event_type': 'medication_logged',
      'title': 'Dose Logged',
      'description':
          '${profile.fullName ?? 'Someone'} logged ${med.medicationName}$dosageSuffix (as needed) · Logged: $loggedLabel',
      'battery_level': batteryLevel,
    });

    ref.invalidate(allDoseLogsProvider);
    ref.invalidate(familyMedicationsProvider);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('✓ ${med.medicationName} dose logged!'),
          backgroundColor: ShieldColors.safeZoneGreen,
        ),
      );
    }

    final members = await supabase
        .from('family_members')
        .select('user_id, role')
        .eq('family_id', profile.familyId);

    for (final m in members) {
      final targetUserId = m['user_id'];
      final role = (m['role'] as String?)?.toLowerCase().trim() ?? '';
      if (targetUserId == profile.userId) continue;
      if (role != 'leader' && role != 'monitor') continue;
      try {
        await supabase.functions.invoke(
          'push-router',
          body: {
            "target_user_id": targetUserId,
            "title": "Dose Logged",
            "body":
                "${profile.fullName ?? 'Someone'} logged ${med.medicationName}$dosageSuffix (as needed)\nLogged: $loggedLabel",
            "action": "log_dose",
          },
        );
      } catch (e) {
        debugPrint("Push failed: $e");
      }
    }
  }

  // Future<void> _logDose(Medication med) async {
  //   if (_loggingMedicationId != null) return;
  //
  //   setState(() {
  //     _loggingMedicationId = med.id;
  //   });
  //
  //   try {
  //     final profile = await ref.read(currentUserProfileProvider.future);
  //     if (profile == null) return;
  //
  //     final now = DateTime.now().toUtc();
  //     int batteryLevel =
  //         100; // Safe default for simulators and aggressive background iOS policies
  //     try {
  //       final battery = Battery();
  //       batteryLevel = await battery.batteryLevel;
  //     } catch (e) {
  //       debugPrint(
  //         'Battery info not available over isolate, using default: $e',
  //       );
  //     }
  //     final supabase = Supabase.instance.client;
  //
  //     // Get the CURRENT scheduled dose information
  //     // final medData = await supabase
  //     //     .from('medications')
  //     //     .select('scheduled_at, recurrence, days_of_week, reminder_sent')
  //     //     .eq('id', med.id)
  //     //     .single();
  //     final medData = await supabase
  //         .from('medications')
  //         .select('scheduled_at, recurrence, days_of_week, reminder_sent')
  //         .eq('id', med.id)
  //         .single();
  //
  //     final isAsNeeded =
  //         medData['recurrence'] == 'as_needed' ||
  //         medData['scheduled_at'] == null;
  //
  //     if (isAsNeeded) {
  //       await _logAsNeededDose(med, profile, now, batteryLevel);
  //       return;
  //     }
  //
  //     final scheduledAt = DateTime.parse(
  //       medData['scheduled_at'].toString(),
  //     ).toUtc();
  //     // final scheduledAt = DateTime.parse(
  //     //   medData['scheduled_at'].toString(),
  //     // ).toUtc();
  //
  //     // Allow logging 1 hour BEFORE until 1 hour AFTER
  //     final loggingWindowStart = scheduledAt.subtract(const Duration(hours: 1));
  //
  //     final loggingWindowEnd = scheduledAt.add(const Duration(hours: 1));
  //
  //     // ---------------------------------------------------------
  //     // 1. TOO EARLY
  //     // ---------------------------------------------------------
  //     if (now.isBefore(loggingWindowStart)) {
  //       final difference = loggingWindowStart.difference(now);
  //
  //       final hours = difference.inHours;
  //       final minutes = difference.inMinutes % 60;
  //       final seconds = difference.inSeconds % 60;
  //
  //       if (mounted) {
  //         ScaffoldMessenger.of(context).showSnackBar(
  //           SnackBar(
  //             content: Text(
  //               hours > 0
  //                   ? 'Medication can be logged in ${hours}h ${minutes}m ${seconds}s.'
  //                   : minutes > 0
  //                   ? 'Medication can be logged in ${minutes}m ${seconds}s.'
  //                   : 'Medication can be logged in ${seconds}s.',
  //             ),
  //           ),
  //         );
  //       }
  //
  //       return;
  //     }
  //
  //     // ---------------------------------------------------------
  //     // 2. LOGGING WINDOW EXPIRED
  //     // ---------------------------------------------------------
  //     if (now.isAfter(loggingWindowEnd)) {
  //       if (mounted) {
  //         ScaffoldMessenger.of(context).showSnackBar(
  //           const SnackBar(
  //             content: Text('The medication logging window has expired.'),
  //           ),
  //         );
  //       }
  //
  //       return;
  //     }
  //
  //     // ---------------------------------------------------------
  //     // 3. CHECK IF THIS DOSE WAS ALREADY LOGGED
  //     // ---------------------------------------------------------
  //     final existingLog = await supabase
  //         .from('dose_logs')
  //         .select('id, status')
  //         .eq('medication_id', med.id)
  //         .eq('scheduled_at', scheduledAt.toIso8601String())
  //         .maybeSingle();
  //
  //     if (existingLog != null) {
  //       if (mounted) {
  //         ScaffoldMessenger.of(context).showSnackBar(
  //           const SnackBar(content: Text('Medication already recorded.')),
  //         );
  //       }
  //
  //       return;
  //     }
  //     await Supabase.instance.client.from('dose_logs').insert({
  //       'medication_id': med.id,
  //       'user_id': med.assignedTo,
  //       'family_id': profile.familyId,
  //       'scheduled_at': now.toIso8601String(),
  //       'taken_at': now.toIso8601String(),
  //       'status': 'taken',
  //     });
  //     // final medData = await Supabase.instance.client
  //     //     .from('medications')
  //     //     .select('scheduled_at, recurrence, days_of_week')
  //     //     .eq('id', med.id)
  //     //     .single();
  //
  //     DateTime nextDate = DateTime.parse(medData['scheduled_at']);
  //
  //     switch (medData['recurrence']) {
  //       case 'daily':
  //         nextDate = nextDate.add(const Duration(days: 1));
  //         break;
  //
  //       case 'every_other_day':
  //         nextDate = nextDate.add(const Duration(days: 2));
  //         break;
  //
  //       case 'weekly':
  //         final days = List<int>.from(medData['days_of_week'] ?? [])..sort();
  //
  //         if (days.isEmpty) {
  //           nextDate = nextDate.add(const Duration(days: 7));
  //         } else {
  //           final currentDay = nextDate.weekday % 7;
  //
  //           int? found;
  //
  //           for (final d in days) {
  //             if (d > currentDay) {
  //               found = d;
  //               break;
  //             }
  //           }
  //
  //           found ??= days.first + 7;
  //
  //           nextDate = nextDate.add(Duration(days: found - currentDay));
  //         }
  //
  //         break;
  //
  //       case 'monthly':
  //         nextDate = DateTime(
  //           nextDate.year,
  //           nextDate.month + 1,
  //           nextDate.day,
  //           nextDate.hour,
  //           nextDate.minute,
  //         );
  //         break;
  //
  //       default:
  //         break;
  //     }
  //     await Supabase.instance.client
  //         .from('medications')
  //         .update({
  //           'scheduled_at': nextDate.toUtc().toIso8601String(),
  //
  //           'reminder_sent': false,
  //           'reminder_sent_at': null,
  //         })
  //         .eq('id', med.id);
  //     await logWellEvent(Supabase.instance.client, {
  //       'family_id': profile.familyId,
  //       'user_id': profile.userId,
  //       'event_type': 'medication_logged',
  //       'title': 'Medication Taken',
  //       'description':
  //           '${profile.fullName ?? 'Someone'} logged ${med.medicationName} (${med.dosage})',
  //       'battery_level': batteryLevel,
  //     });
  //
  //     // IMPORTANT
  //     ref.invalidate(allDoseLogsProvider);
  //     ref.invalidate(familyMedicationsProvider);
  //
  //     if (mounted) {
  //       ScaffoldMessenger.of(context).showSnackBar(
  //         SnackBar(
  //           content: Text('✓ ${med.medicationName} dose logged!'),
  //           backgroundColor: ShieldColors.safeZoneGreen,
  //         ),
  //       );
  //     }
  //
  //     // Send push
  //     final members = await Supabase.instance.client
  //         .from('family_members')
  //         .select('user_id')
  //         .eq('family_id', profile.familyId);
  //
  //     for (final m in members) {
  //       final targetUserId = m['user_id'];
  //
  //       if (targetUserId == profile.userId) continue;
  //
  //       try {
  //         await Supabase.instance.client.functions.invoke(
  //           'push-router',
  //           body: {
  //             "target_user_id": targetUserId,
  //             "title": "Medications",
  //             "body":
  //                 "${profile.fullName ?? 'Someone'}: ${med.medicationName} dose logged",
  //             "action": "log_dose",
  //           },
  //         );
  //       } catch (e) {
  //         debugPrint("Push failed: $e");
  //       }
  //     }
  //   } catch (e) {
  //     debugPrint('[Medication] Error logging dose: $e');
  //
  //     if (mounted) {
  //       ScaffoldMessenger.of(context).showSnackBar(
  //         SnackBar(
  //           content: Text('Error logging dose: $e'),
  //           backgroundColor: Colors.red,
  //         ),
  //       );
  //     }
  //   } finally {
  //     if (mounted) {
  //       setState(() {
  //         _loggingMedicationId = null;
  //       });
  //     }
  //   }
  // }

  Future<void> _logDose(
    Medication med, {
    DateTime? doseScheduledAt,
    List<DoseLog>? knownLogs,
  }) async {
    if (_loggingMedicationIds.contains(med.id)) return;

    setState(() {
      _loggingMedicationIds.add(med.id);
    });

    try {
      final profile = await ref.read(currentUserProfileProvider.future);
      if (profile == null) return;

      final now = DateTime.now().toUtc();
      int batteryLevel =
          100; // Safe default for simulators and aggressive background iOS policies
      try {
        final battery = Battery();
        batteryLevel = await battery.batteryLevel;
      } catch (e) {
        debugPrint(
          'Battery info not available over isolate, using default: $e',
        );
      }
      // final now = DateTime.now().toUtc();
      final outcome = await DoseLoggingService.logTaken(
        med: med,
        familyId: profile.familyId,
        doseScheduledAt: doseScheduledAt,
      );

      if (!outcome.didLog) {
        final message = DoseLoggingService.messageForBlocked(outcome);
        if (message != null && mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
        return;
      }

      if (outcome.status == DoseLogStatus.asNeeded) {
        await DoseNotificationService.instance.cancelMedication(med.id);
        //await DoseLiveActivityService.instance.end(med.id);
        await DoseLiveActivityService.instance.reschedule(
          med,
          takenToday: true,
        );
        await _logAsNeededDose(med, profile, now, batteryLevel);
        return;
      }

      final doseLabel = DateFormat(
        'd MMM yyyy, h:mm a',
      ).format(outcome.scheduledAt.toLocal());
      final loggedLabel = DateFormat(
        'd MMM yyyy, h:mm a',
      ).format(DateTime.now());
      final dosageSuffix = med.dosage.isEmpty ? '' : ' (${med.dosage})';

      await logWellEvent(Supabase.instance.client, {
        'family_id': profile.familyId,
        'user_id': profile.userId,
        'user_name': profile.fullName,
        'event_type': 'medication_logged',
        'title': 'Dose Logged',
        'description':
            '${profile.fullName ?? 'Someone'} logged ${med.medicationName}$dosageSuffix · Dose: $doseLabel · Logged: $loggedLabel',
        'battery_level': batteryLevel,
      });

      // IMPORTANT
      ref.invalidate(allDoseLogsProvider);
      ref.invalidate(familyMedicationsProvider);
      await DoseNotificationService.instance.cancelMedication(med.id);
      await DoseLiveActivityService.instance.end(med.id);
      try {
        final meds = await ref.read(familyMedicationsProvider.future);
        await _syncDoseReminders(meds, profile.userId);
      } catch (e) {
        debugPrint('[DoseSync] resync after log failed: $e');
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✓ ${med.medicationName} dose logged!'),
            backgroundColor: ShieldColors.safeZoneGreen,
          ),
        );
      }

      // Send push
      final members = await Supabase.instance.client
          .from('family_members')
          .select('user_id, role')
          .eq('family_id', profile.familyId);

      for (final m in members) {
        final targetUserId = m['user_id'];
        final role = (m['role'] as String?)?.toLowerCase().trim() ?? '';

        if (targetUserId == profile.userId) continue;
        if (role != 'leader' && role != 'monitor') continue;

        try {
          await Supabase.instance.client.functions.invoke(
            'push-router',
            body: {
              "target_user_id": targetUserId,
              "title": "Dose Logged",
              "body":
                  "${profile.fullName ?? 'Someone'} logged ${med.medicationName}$dosageSuffix\nDose: $doseLabel\nLogged: $loggedLabel",
              "action": "log_dose",
            },
          );
        } catch (e) {
          debugPrint("Push failed: $e");
        }
      }
    } catch (e) {
      debugPrint('[Medication] Error logging dose: $e');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error logging dose: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _loggingMedicationIds.remove(med.id);
      if (mounted) setState(() {});
    }
  }

  Stream<List<Map<String, dynamic>>> streamMissedCheckIns(String userId) {
    const missedStatuses = {
      'Missed check-in',
      'Emergency escalation - repeated no-check-in alert',
    };

    // rows are already newest first; if the latest row is a real check-in the
    // missed state is resolved. An acknowledged missed row is resolved too:
    // pressing I NEED HELP (SOS) acknowledges it without adding a check-in.
    List<Map<String, dynamic>> latestMissed(List<Map<String, dynamic>> rows) {
      if (rows.isEmpty) return <Map<String, dynamic>>[];
      final latest = rows.first;
      if (latest['acknowledged'] == true) return <Map<String, dynamic>>[];
      return missedStatuses.contains(latest['status_message'])
          ? [latest]
          : <Map<String, dynamic>>[];
    }

    return resilientRealtimeStream<List<Map<String, dynamic>>>(
      debugLabel: 'check_ins',
      realtime: () => Supabase.instance.client
          .from('check_ins')
          .stream(primaryKey: ['id'])
          .eq('user_id', userId) // filter on the server
          .order('created_at', ascending: false) // newest first
          .limit(10)
          .map(latestMissed),
      fetch: () async {
        final rows = await Supabase.instance.client
            .from('check_ins')
            .select()
            .eq('user_id', userId)
            .order('created_at', ascending: false)
            .limit(10);
        return latestMissed(List<Map<String, dynamic>>.from(rows));
      },
    );
  }

  /// Keeps a single subscription to the check-in schedules per user. Creating
  /// the stream inside build() re-subscribed to realtime on every rebuild,
  /// which repeatedly timed out and left the countdown card without data.
  Stream<List<Map<String, dynamic>>> _checkinSchedulesStream(
    SafetyRepository safetyRepo,
    String userId,
  ) {
    if (_schedulesKey != userId || _schedulesStream == null) {
      _schedulesKey = userId;
      _schedulesStream = safetyRepo.streamMyCheckinSchedules(userId);
    }
    return _schedulesStream!;
  }

  Future<void> _resolveDueSchedules(String userId) async {
    final nowUtc = DateTime.now().toUtc();

    final dueSchedules = await Supabase.instance.client
        .from('checkin_schedules')
        .select()
        .eq('assigned_user_id', userId)
        .eq('is_active', true)
        .eq('is_completed', false)
        .lte('scheduled_at', nowUtc.toIso8601String());

    for (final schedule in dueSchedules) {
      final recurrence = schedule['recurrence'] as String?;
      final isRecurring =
          recurrence == 'daily' ||
          recurrence == 'every_other_day' ||
          recurrence == 'weekly' ||
          recurrence == 'monthly';

      if (isRecurring) {
        DateTime nextDate = DateTime.parse(schedule['scheduled_at']).toUtc();

        DateTime nextOccurrence(DateTime from) {
          switch (recurrence) {
            case 'daily':
              return from.add(const Duration(days: 1));
            case 'every_other_day':
              return from.add(const Duration(days: 2));
            case 'weekly':
              final days = List<int>.from(schedule['days_of_week'] ?? []);
              if (days.isEmpty) {
                return from.add(const Duration(days: 7));
              }
              final currentDay = from.weekday % 7;
              int? found;
              for (final d in days) {
                if (d > currentDay) {
                  found = d;
                  break;
                }
              }
              found ??= days.first + 7;
              final diff = found - currentDay;
              return from.add(Duration(days: diff > 0 ? diff : 7));
            case 'monthly':
              return DateTime(
                from.year,
                from.month + 1,
                from.day,
                from.hour,
                from.minute,
              );
            default:
              return from.add(const Duration(days: 1));
          }
        }

        // One click clears all missed occurrences. Jump to the first
        // occurrence that is still in the future: today's time when it has
        // not passed yet, otherwise the next date and time.
        var guard = 0;
        do {
          nextDate = nextOccurrence(nextDate);
          guard++;
        } while (!nextDate.isAfter(nowUtc) && guard < 10000);

        await Supabase.instance.client
            .from('checkin_schedules')
            .update({
              'status': 'pending',
              'completed_at': DateTime.now().toIso8601String(),
              'scheduled_at': nextDate.toIso8601String(),
              'reminder_sent': false,
              'reminder_sent_at': null,
              'missed_alert_sent': false,
              'missed_alert_sent_at': null,
              'last_emergency_alert_at': null, // 🔑 stops the repeat loop
            })
            .eq('id', schedule['id']);
      } else {
        await Supabase.instance.client
            .from('checkin_schedules')
            .update({
              'is_completed': true,
              'completed_at': DateTime.now().toIso8601String(),
              'status': 'completed',
              'last_emergency_alert_at': null, // 🔑 stops the repeat loop
            })
            .eq('id', schedule['id']);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(currentUserProfileProvider);
    final medicationsAsync = ref.watch(familyMedicationsProvider);

    return Scaffold(
      backgroundColor: ShieldColors.activeTeal,
      body: /*isLoad
          ? Expanded(
              child: Container(
                width: double.infinity,
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(24),
                    topRight: Radius.circular(24),
                  ),
                ),
                child: const ShieldLoader(),
              ),
            )
          : */ GestureDetector(
        onTap: () {
          FocusScope.of(context).unfocus();
        },
        child: SafeArea(
          child: profileAsync.when(
            data: (profile) {
              if (profile == null) {
                return const Center(child: Text('No profile found.'));
              }

              final toolsRepo = ref.watch(toolsRepositoryProvider);
              final safetyRepo = ref.watch(safetyRepositoryProvider);
              final avatarUrl = _stampedAvatar(profile.avatarUrl);
              return Column(
                children: [
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: 18),
                    margin: EdgeInsets.symmetric(vertical: 10),
                    child: Row(
                      children: [
                        Image.asset('assets/logo.png', height: 40, width: 40),
                        SizedBox(width: 6),
                        Text(
                          "Well-Check",
                          style: Theme.of(context).textTheme.headlineSmall
                              ?.copyWith(
                                color: ShieldColors.backgroundWhite,
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                              ),
                        ),
                        Spacer(),
                        GestureDetector(
                          onTap: () {
                            showModalBottomSheet(
                              context: context,
                              isScrollControlled: true,
                              backgroundColor: Colors.transparent,
                              builder: (_) => const ProfileSettingsView(),
                            );
                          },
                          child: Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.grey.shade300,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                            child: avatarUrl != null
                                ? ClipRRect(
                                    borderRadius: BorderRadius.circular(26),
                                    child: Image.network(
                                      avatarUrl,
                                      fit: BoxFit.cover,
                                      gaplessPlayback: true,
                                    ),
                                  )
                                : const Icon(Icons.person, color: Colors.grey),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(height: 6),
                  if (isLoad) ...[
                    Expanded(
                      child: Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: Colors.grey.shade50,
                          borderRadius: const BorderRadius.only(
                            topLeft: Radius.circular(24),
                            topRight: Radius.circular(24),
                          ),
                        ),
                        child: const ShieldLoader(),
                      ),
                    ),
                  ] else ...[
                    Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 27,
                      ),
                      decoration: BoxDecoration(
                        color: ShieldColors.softMint,

                        borderRadius: BorderRadius.only(
                          topLeft: Radius.circular(24),
                          topRight: Radius.circular(24),
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Hi, ${profile.fullName?.split(' ').first ?? 'there'}!',
                                  style: Theme.of(context)
                                      .textTheme
                                      .headlineMedium
                                      ?.copyWith(
                                        fontWeight: FontWeight.bold,
                                        color: ShieldColors.textBody,
                                      ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  "You're safe & connected",
                                  style: Theme.of(context).textTheme.bodyLarge
                                      ?.copyWith(color: ShieldColors.textLabel),
                                ),
                              ],
                            ),
                          ),

                          // Profile avatar — taps to open ProfileSettingsView
                        ],
                      ),
                    ),
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 18.0),

                        decoration: BoxDecoration(color: ShieldColors.softMint),
                        child: RefreshIndicator(
                          onRefresh: () async {
                            ref.invalidate(familyMedicationsProvider);
                            ref.invalidate(safetyRepositoryProvider);
                            ref.invalidate(toolsRepositoryProvider);
                          },
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // Header
                                const SizedBox(height: 10),
                                StreamBuilder<List<Map<String, dynamic>>>(
                                  stream: _missedStream,
                                  builder: (context, snapshot) {
                                    final missed = snapshot.data ?? [];
                                    final locallyDue = _localDue != null;
                                    final dismissed =
                                        missed.isNotEmpty &&
                                        missed.first['id'] ==
                                            _dismissedMissedId;

                                    if ((missed.isEmpty || dismissed) &&
                                        !locallyDue) {
                                      missedCheckIn = null;
                                      return const SizedBox();
                                    }

                                    // Inside the grace window nothing has been
                                    // missed yet: nudge with the friendly card.
                                    if (locallyDue && _inGracePeriod) {
                                      missedCheckIn = null;
                                      return _timeToCheckInCard();
                                    }

                                    // The card can be shown before the server
                                    // writes the missed row; only the server
                                    // row carries the family id, which
                                    // _imOkayPressed falls back to the profile.
                                    missedCheckIn = missed.isEmpty
                                        ? null
                                        : missed.first;

                                    return Container(
                                      margin: const EdgeInsets.only(
                                        bottom: 16,
                                        right: 6,
                                        left: 6,
                                        top: 12,
                                      ),
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(24),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(
                                              alpha: 0.05,
                                            ),
                                            blurRadius: 12,
                                            offset: const Offset(0, 4),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.center,
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.all(20),
                                            decoration: const BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: ShieldColors.softMint,
                                            ),
                                            child: const Icon(
                                              Icons
                                                  .notification_important_outlined,
                                              color: ShieldColors.activeTeal,
                                              size: 46,
                                            ),
                                          ),
                                          const SizedBox(height: 18),

                                          const Text(
                                            'You missed your\nscheduled check-in',
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 30,
                                              height: 1.2,
                                              fontWeight: FontWeight.w800,
                                              color: ShieldColors.activeTeal,
                                            ),
                                          ),

                                          const SizedBox(height: 20),

                                          Column(
                                            children: [
                                              GestureDetector(
                                                onTap: () async {
                                                  if (imOkayLoad) return;
                                                  await _imOkayPressed();

                                                  if (!mounted) return;

                                                  setState(() {
                                                    missedCheckIn = null;
                                                  });
                                                },
                                                child: Container(
                                                  width: double.infinity,
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        vertical: 20,
                                                        horizontal: 16,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color:
                                                        ShieldColors.activeTeal,

                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          16,
                                                        ),
                                                  ),
                                                  child: imOkayLoad
                                                      ? Center(
                                                          child:
                                                              CircularProgressIndicator(
                                                                color: Colors
                                                                    .white,
                                                              ),
                                                        )
                                                      : Row(
                                                          mainAxisAlignment:
                                                              MainAxisAlignment
                                                                  .center,
                                                          children: [
                                                            Icon(
                                                              Icons
                                                                  .check_circle_outline,
                                                              size: 30,
                                                              color:
                                                                  Colors.white,
                                                            ),
                                                            SizedBox(width: 12),
                                                            SizedBox(
                                                              child: const Text(
                                                                "I'M OKAY",
                                                                style: TextStyle(
                                                                  fontSize: 26,
                                                                  letterSpacing:
                                                                      0.8,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w800,
                                                                  color: Colors
                                                                      .white,
                                                                ),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                ),
                                              ),

                                              const SizedBox(height: 12),
                                              GestureDetector(
                                                onTap: () async {
                                                  _startSosCountdown();
                                                },
                                                child: Container(
                                                  width: double.infinity,
                                                  decoration: BoxDecoration(
                                                    color:
                                                        ShieldColors.urgentRed,

                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          16,
                                                        ),
                                                  ),
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        vertical: 20,
                                                        horizontal: 16,
                                                      ),
                                                  child: Row(
                                                    mainAxisAlignment:
                                                        MainAxisAlignment
                                                            .center,
                                                    children: [
                                                      Icon(
                                                        Icons.support,
                                                        size: 32,
                                                        color: Colors.white,
                                                      ),
                                                      SizedBox(width: 12),
                                                      SizedBox(
                                                        child: const Text(
                                                          "I NEED HELP",
                                                          style: TextStyle(
                                                            fontSize: 26,
                                                            letterSpacing: 0.8,
                                                            fontWeight:
                                                                FontWeight.w800,
                                                            color: Colors.white,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(height: 12),

                                              TextField(
                                                controller: notesController,
                                                maxLines: 1,
                                                textAlign: TextAlign.start,
                                                focusNode: notesFocus,
                                                decoration: InputDecoration(
                                                  fillColor:
                                                      ShieldColors.tealWash,
                                                  hintText:
                                                      "Add a note (optional)",

                                                  prefixIcon: Icon(
                                                    Icons.edit,
                                                    color: Colors.grey.shade500,
                                                    size: 15,
                                                  ),
                                                  enabledBorder:
                                                      OutlineInputBorder(
                                                        borderSide: BorderSide(
                                                          color: ShieldColors
                                                              .tealWash,
                                                        ),
                                                      ),
                                                  border: OutlineInputBorder(),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),

                                //const SizedBox(height: 10),
                                const EmergencyAlarmCard(),
                                const PendingActionsCard(),

                                //     const SizedBox(height: 10),
                                medicationsAsync.when(
                                  data: (medications) {
                                    final activeMeds = medications
                                        .where(
                                          (m) =>
                                              m.isActive &&
                                              m.assignedTo == profile.userId,
                                        )
                                        .toList();

                                    if (activeMeds.isEmpty) {
                                      return const SizedBox.shrink();
                                    }

                                    return Container(
                                      margin: const EdgeInsets.only(
                                        bottom: 18,
                                        top: 18,
                                      ),
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(20),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(
                                              alpha: 0.04,
                                            ),
                                            blurRadius: 10,
                                            offset: const Offset(0, 4),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            'MEDICATION MONITOR',
                                            style: Theme.of(context)
                                                .textTheme
                                                .labelMedium
                                                ?.copyWith(
                                                  color: ShieldColors.textLabel,
                                                  fontWeight: FontWeight.bold,
                                                  letterSpacing: 1.2,
                                                ),
                                          ),

                                          const SizedBox(height: 14),

                                          ...activeMeds.map((med) {
                                            final allLogsAsync = ref.watch(
                                              allDoseLogsProvider,
                                            );
                                            final logs =
                                                allLogsAsync.value ?? [];
                                            final now = DateTime.now();

                                            final medicationLogs = logs
                                                .where(
                                                  (l) =>
                                                      l.medicationId ==
                                                          med.id &&
                                                      (l.status == 'taken' ||
                                                          l.status ==
                                                              'not_taken'),
                                                )
                                                .toList();

                                            final isTakenToday = medicationLogs
                                                .any((l) {
                                                  final takenAt = l.takenAt;
                                                  return l.status == 'taken' &&
                                                      takenAt != null &&
                                                      takenAt.year ==
                                                          now.year &&
                                                      takenAt.month ==
                                                          now.month &&
                                                      takenAt.day == now.day;
                                                });

                                            final pendingToday = med
                                                .nextUnloggedDoseForDate(
                                                  now,
                                                  medicationLogs,
                                                );
                                            final nextDose = med
                                                .nextActionableDose(
                                                  now,
                                                  medicationLogs,
                                                );

                                            // A dose is still outstanding today: keep
                                            // the Log Dose button until every
                                            // scheduled time has been handled.
                                            final showLogButton =
                                                med.scheduleTimes.isEmpty
                                                ? !isTakenToday
                                                : pendingToday != null;
                                            final showUntilNext =
                                                !showLogButton;

                                            return Container(
                                              margin: const EdgeInsets.only(
                                                bottom: 12,
                                              ),
                                              padding: const EdgeInsets.all(14),
                                              decoration: BoxDecoration(
                                                color: Colors.grey.shade50,
                                                borderRadius:
                                                    BorderRadius.circular(16),
                                                border: Border.all(
                                                  color: Colors.black
                                                      .withValues(alpha: 0.2),
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisAlignment:
                                                    MainAxisAlignment
                                                        .spaceBetween,
                                                children: [
                                                  Icon(
                                                    Icons.local_hospital,
                                                    color: Colors.purple,
                                                    size: 26,
                                                  ),

                                                  const SizedBox(width: 7),

                                                  Expanded(
                                                    child: Row(
                                                      children: [
                                                        Expanded(
                                                          child: Column(
                                                            crossAxisAlignment:
                                                                CrossAxisAlignment
                                                                    .start,
                                                            children: [
                                                              Text(
                                                                med.medicationName,
                                                                style: const TextStyle(
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .bold,
                                                                  fontSize: 15,
                                                                ),
                                                              ),

                                                              const SizedBox(
                                                                height: 4,
                                                              ),

                                                              Text(
                                                                '${med.dosage} • ${med.scheduleSummary}',
                                                                style: TextStyle(
                                                                  color: Colors
                                                                      .grey
                                                                      .shade700,
                                                                  fontSize: 12,
                                                                ),
                                                              ),

                                                              if (med.doctor !=
                                                                  null) ...[
                                                                SizedBox(
                                                                  height: 5,
                                                                ),

                                                                RichText(
                                                                  text: TextSpan(
                                                                    style: TextStyle(
                                                                      color: Colors
                                                                          .blueGrey,
                                                                      fontSize:
                                                                          12,
                                                                      fontWeight:
                                                                          FontWeight
                                                                              .w500,
                                                                    ),
                                                                    children: [
                                                                      TextSpan(
                                                                        text:
                                                                            'Prescribing doctor: ',
                                                                      ),
                                                                      TextSpan(
                                                                        text: med
                                                                            .doctor,
                                                                        style: TextStyle(
                                                                          fontWeight:
                                                                              FontWeight.bold,
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ),
                                                                ),
                                                              ],
                                                              if (med.instructions !=
                                                                  null) ...[
                                                                SizedBox(
                                                                  height: 5,
                                                                ),
                                                                RichText(
                                                                  text: TextSpan(
                                                                    style: TextStyle(
                                                                      color: Colors
                                                                          .blueGrey,
                                                                      fontSize:
                                                                          12,
                                                                      fontWeight:
                                                                          FontWeight
                                                                              .w500,
                                                                    ),
                                                                    children: [
                                                                      TextSpan(
                                                                        text:
                                                                            'Instruction: ',
                                                                      ),
                                                                      TextSpan(
                                                                        text: med
                                                                            .instructions,
                                                                        style: TextStyle(
                                                                          fontWeight:
                                                                              FontWeight.bold,
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ),
                                                                ),
                                                              ],
                                                              SizedBox(
                                                                height: 5,
                                                              ),

                                                              // if (nextDose !=
                                                              //     null) ...[
                                                              //   const SizedBox(
                                                              //     height: 4,
                                                              //   ),
                                                              //
                                                              //   Text(
                                                              //     'At ${DateFormat.jm().format(nextDose)}',
                                                              //     style: TextStyle(
                                                              //       color: Colors
                                                              //           .grey
                                                              //           .shade600,
                                                              //       fontSize: 11,
                                                              //     ),
                                                              //   ),
                                                              // ],
                                                            ],
                                                          ),
                                                        ),
                                                        Expanded(
                                                          child: Column(
                                                            crossAxisAlignment:
                                                                CrossAxisAlignment
                                                                    .end,
                                                            mainAxisAlignment:
                                                                MainAxisAlignment
                                                                    .end,
                                                            children: [
                                                              Row(
                                                                mainAxisAlignment:
                                                                    MainAxisAlignment
                                                                        .end,
                                                                children: [
                                                                  if (nextDose !=
                                                                      null)
                                                                    StreamBuilder(
                                                                      stream: Stream.periodic(
                                                                        const Duration(
                                                                          seconds:
                                                                              1,
                                                                        ),
                                                                      ),
                                                                      builder:
                                                                          (
                                                                            context,
                                                                            snapshot,
                                                                          ) {
                                                                            final diff =
                                                                                nextDose?.difference(
                                                                                  DateTime.now(),
                                                                                ) ??
                                                                                Duration.zero;

                                                                            // Prevent negative values
                                                                            final safeDiff =
                                                                                diff.isNegative
                                                                                ? Duration.zero
                                                                                : diff;

                                                                            final text =
                                                                                '${safeDiff.inHours.toString().padLeft(2, '0')}h '
                                                                                '${safeDiff.inMinutes.remainder(60).toString().padLeft(2, '0')}m '
                                                                                '${safeDiff.inSeconds.remainder(60).toString().padLeft(2, '0')}s';

                                                                            return Text(
                                                                              text,
                                                                              style: TextStyle(
                                                                                color: ShieldColors.activeTeal,
                                                                                fontWeight: FontWeight.w600,
                                                                                fontSize: 12,
                                                                              ),
                                                                            );
                                                                          },
                                                                    ),
                                                                ],
                                                              ),
                                                              if (nextDose !=
                                                                  null)
                                                                Text(
                                                                  'Next: ${DateFormat.jm().format(nextDose)}',
                                                                  style: TextStyle(
                                                                    fontSize:
                                                                        11,
                                                                    color: Colors
                                                                        .grey
                                                                        .shade600,
                                                                  ),
                                                                ),
                                                              if (showUntilNext)
                                                                Text(
                                                                  "Until Next Dose",
                                                                  style: TextStyle(
                                                                    fontSize:
                                                                        12,
                                                                    fontWeight:
                                                                        FontWeight
                                                                            .bold,
                                                                    color: ShieldColors
                                                                        .activeTeal,
                                                                  ),
                                                                )
                                                              else
                                                                SizedBox(
                                                                  width: 110,
                                                                  height: 34,
                                                                  child: ElevatedButton(
                                                                    onPressed:
                                                                        _isLoggingMed(
                                                                          med.id,
                                                                        )
                                                                        ? null
                                                                        : () => _logDose(
                                                                            med,
                                                                            doseScheduledAt:
                                                                                pendingToday,
                                                                            knownLogs:
                                                                                medicationLogs,
                                                                          ),

                                                                    style: ElevatedButton.styleFrom(
                                                                      backgroundColor:
                                                                          ShieldColors
                                                                              .activeTeal,
                                                                      foregroundColor:
                                                                          Colors
                                                                              .white,
                                                                      elevation:
                                                                          0,
                                                                      padding:
                                                                          EdgeInsets
                                                                              .zero,
                                                                      shape: RoundedRectangleBorder(
                                                                        borderRadius:
                                                                            BorderRadius.circular(
                                                                              10,
                                                                            ),
                                                                      ),
                                                                    ),

                                                                    child:
                                                                        _isLoggingMed(
                                                                          med.id,
                                                                        )
                                                                        ? const SizedBox(
                                                                            width:
                                                                                14,
                                                                            height:
                                                                                14,
                                                                            child: CircularProgressIndicator(
                                                                              strokeWidth: 2,
                                                                              color: Colors.white,
                                                                            ),
                                                                          )
                                                                        : const Row(
                                                                            mainAxisAlignment:
                                                                                MainAxisAlignment.center,
                                                                            children: [
                                                                              Icon(
                                                                                Icons.check_circle_outline,
                                                                                size: 15,
                                                                              ),
                                                                              SizedBox(
                                                                                width: 5,
                                                                              ),
                                                                              Text(
                                                                                "Log Dose",
                                                                                style: TextStyle(
                                                                                  fontSize: 11,
                                                                                  fontWeight: FontWeight.w600,
                                                                                ),
                                                                              ),
                                                                            ],
                                                                          ),
                                                                  ),
                                                                ),
                                                            ],
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            );
                                          }),
                                        ],
                                      ),
                                    );
                                  },
                                  loading: () => const Center(
                                    child: Padding(
                                      padding: EdgeInsets.all(20),
                                      child: CircularProgressIndicator(),
                                    ),
                                  ),
                                  error: (e, st) => const SizedBox.shrink(),
                                ),
                                //  const SizedBox(height: 24),
                                StreamBuilder<List<Map<String, dynamic>>>(
                                  stream: _checkinSchedulesStream(
                                    safetyRepo,
                                    profile.userId,
                                  ),
                                  builder: (context, snapshot) {
                                    final schedules = snapshot.data ?? [];
                                    if (schedules.isEmpty) {
                                      return const SizedBox.shrink();
                                    }

                                    // Get next upcoming checkin
                                    DateTime? nextCheckin;
                                    Map<String, dynamic>? selectedSchedule;
                                    for (final s in schedules) {
                                      final next = _getNextCheckinTime(s);

                                      if (next == null) continue;
                                      if (nextCheckin == null ||
                                          next.isBefore(nextCheckin)) {
                                        nextCheckin = next;
                                        selectedSchedule = s;
                                      }
                                    }

                                    if (nextCheckin == null ||
                                        selectedSchedule == null) {
                                      return const SizedBox.shrink();
                                    }

                                    // Arm the local "missed now" transition so
                                    // the missed card opens the second the
                                    // countdown ends.
                                    _armDueTimer(nextCheckin);
                                    if (_localDue == nextCheckin ||
                                        _acknowledgedDue == nextCheckin) {
                                      // The missed card has taken over this
                                      // occurrence.
                                      return const SizedBox.shrink();
                                    }

                                    final scheduleId = selectedSchedule['id'];

                                    return _NextCheckinCard(
                                      nextCheckin: nextCheckin,
                                      profile: profile,
                                      scheduleId: scheduleId,
                                    );
                                  },
                                ),
                                // Safe Zones Status
                                Text(
                                  'YOUR SAFE ZONES',
                                  style: Theme.of(context).textTheme.labelMedium
                                      ?.copyWith(
                                        fontWeight: FontWeight.bold,
                                        letterSpacing: 1.2,
                                      ),
                                ),
                                const SizedBox(height: 16),
                                StreamBuilder<List<Map<String, dynamic>>>(
                                  stream: toolsRepo.streamAssignedSafeZones(
                                    profile.familyId,
                                    profile.userId,
                                  ),
                                  // stream: _getZonesStream(
                                  //   profile.familyId,
                                  //   profile.userId,
                                  // ),
                                  builder: (context, snapshot) {
                                    if (!snapshot.hasData &&
                                        snapshot.connectionState ==
                                            ConnectionState.waiting &&
                                        !emergencyLoad &&
                                        !isCheckIn) {
                                      return const Center(
                                        child: CircularProgressIndicator(),
                                      );
                                    }
                                    final zones = snapshot.data ?? [];

                                    if (zones.isEmpty) {
                                      return Container(
                                        height: 120,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: ShieldColors.activeTeal
                                              .withOpacity(0.05),
                                          borderRadius:
                                              ShieldDesign.roundedTwelve,
                                        ),
                                        child: const Text(
                                          'No Safe Zones Configured',
                                        ),
                                      );
                                    }

                                    return Column(
                                      children: zones.map((zone) {
                                        bool isInside =
                                            zone['name']
                                                .toString()
                                                .toLowerCase()
                                                .contains('school') ||
                                            zone['name']
                                                .toString()
                                                .toLowerCase()
                                                .contains('home');

                                        return Container(
                                          margin: const EdgeInsets.only(
                                            bottom: 12,
                                          ),
                                          decoration: BoxDecoration(
                                            color: isInside
                                                ? ShieldColors.safeZoneGreen
                                                      .withValues(alpha: 0.1)
                                                : Colors.white,
                                            borderRadius:
                                                ShieldDesign.roundedTwelve,
                                            border: Border.all(
                                              color: isInside
                                                  ? ShieldColors.safeZoneGreen
                                                  : Colors.grey.shade300,
                                            ),
                                          ),
                                          child: ListTile(
                                            leading: Icon(
                                              Icons.location_on,
                                              color: isInside
                                                  ? ShieldColors.safeZoneGreen
                                                  : Colors.grey,
                                            ),
                                            title: Text(
                                              zone['name'],
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                color: ShieldColors.textBody,
                                              ),
                                            ),
                                            subtitle: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                if (zone['address'] != null)
                                                  Text(
                                                    zone['address'],
                                                    style: TextStyle(
                                                      color: Colors.black,
                                                    ),
                                                  ),
                                                Text(
                                                  'Radius: ${zone['radius_meters']}m',
                                                ),
                                              ],
                                            ),
                                            // trailing: isInside
                                            //     ? const Chip(
                                            //         label: Text('ACTIVE'),
                                            //         backgroundColor:
                                            //             ShieldColors
                                            //                 .safeZoneGreen,
                                            //         labelStyle: TextStyle(
                                            //           color: Colors.white,
                                            //           fontSize: 10,
                                            //         ),
                                            //       )
                                            //     : const Text(
                                            //         'Away',
                                            //         style: TextStyle(
                                            //           color: Colors.grey,
                                            //         ),
                                            //       ),
                                          ),
                                        );
                                      }).toList(),
                                    );
                                  },
                                ),

                                const SizedBox(height: 14),
                                // Action Buttons
                                SizedBox(
                                  width: double.infinity,
                                  height: 56,
                                  child: isCheckIn
                                      ? Center(
                                          child: CircularProgressIndicator(),
                                        )
                                      : ElevatedButton.icon(
                                          onPressed: () async {
                                            if (isCheckIn) return;
                                            setState(() {
                                              isCheckIn = true;
                                            });
                                            // Fetch real GPS
                                            double lat = 0.0;
                                            double lng = 0.0;
                                            bool gpsSuccess = false;
                                            try {
                                              LocationPermission perm =
                                                  await Geolocator.checkPermission();
                                              print(perm);
                                              if (perm ==
                                                  LocationPermission.denied) {
                                                perm =
                                                    await Geolocator.requestPermission();
                                                print(perm);
                                                print("adds");
                                              } else if (perm ==
                                                  LocationPermission
                                                      .deniedForever) {
                                                print("openLocationSettings");

                                                await Geolocator.openLocationSettings();
                                              }
                                              if (perm !=
                                                      LocationPermission
                                                          .denied &&
                                                  perm !=
                                                      LocationPermission
                                                          .deniedForever) {
                                                final pos =
                                                    await Geolocator.getCurrentPosition(
                                                      desiredAccuracy:
                                                          LocationAccuracy
                                                              .medium,
                                                      timeLimit: const Duration(
                                                        seconds: 8,
                                                      ),
                                                    );
                                                lat = pos.latitude;
                                                lng = pos.longitude;
                                                gpsSuccess = true;
                                              }
                                            } catch (e) {
                                              setState(() {
                                                isCheckIn = false;
                                              });
                                              print("fdfdf");
                                              // fallback to last known if timeout
                                              try {
                                                final lastPos =
                                                    await Geolocator.getLastKnownPosition();
                                                if (lastPos != null) {
                                                  lat = lastPos.latitude;
                                                  lng = lastPos.longitude;
                                                  gpsSuccess = true;
                                                }
                                              } catch (_) {
                                                setState(() {
                                                  isCheckIn = false;
                                                });
                                              }
                                            }
                                            int level =
                                                100; // Safe default for simulators and aggressive background iOS policies
                                            try {
                                              final battery = Battery();
                                              level =
                                                  await battery.batteryLevel;
                                            } catch (e) {
                                              setState(() {
                                                isCheckIn = false;
                                              });
                                              debugPrint(
                                                'Battery info not available over isolate, using default: $e',
                                              );
                                            }

                                            await safetyRepo.submitPulse(
                                              familyId: profile.familyId,
                                              latitude: lat,
                                              longitude: lng,
                                              batteryLevel: level,
                                              type: 'check_in',
                                            );
                                            await Supabase.instance.client
                                                .from('check_ins')
                                                .insert({
                                                  'family_id': profile.familyId,
                                                  'user_id': profile.userId,
                                                  'latitude': lat,
                                                  'longitude': lng,
                                                  'status_message':
                                                      "Manual check-in",
                                                });
                                            _missedStream =
                                                streamMissedCheckIns(
                                                  profile.userId,
                                                );

                                            await _resolveDueSchedules(
                                              profile.userId,
                                            );
                                            setState(() {
                                              _acknowledgedDue = _localDue;
                                              _localDue = null;
                                              _graceTimer?.cancel();
                                              isCheckIn = false;
                                            });
                                            if (context.mounted) {
                                              showCheckInSuccess(context);
                                              if (!gpsSuccess) {
                                                ScaffoldMessenger.of(
                                                  context,
                                                ).showSnackBar(
                                                  const SnackBar(
                                                    content: Text(
                                                      'Checked in (GPS unavailable)',
                                                    ),
                                                    backgroundColor:
                                                        Colors.orange,
                                                  ),
                                                );
                                              }
                                            }
                                          },
                                          icon: const Icon(
                                            Icons.check_circle_outline,
                                            size: 24,
                                          ),
                                          label: const Text(
                                            'Check In',
                                            style: TextStyle(
                                              fontSize: 17,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor:
                                                ShieldColors.activeTeal,
                                            foregroundColor: Colors.white,
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  ShieldDesign.roundedTwelve,
                                            ),
                                            elevation: 4,
                                          ),
                                        ),
                                ),
                                const SizedBox(height: 12),
                                // Message Family — now opens in-app chat
                                SizedBox(
                                  width: double.infinity,
                                  height: 56,
                                  child: ElevatedButton.icon(
                                    onPressed: () {
                                      showModalBottomSheet(
                                        context: context,
                                        isScrollControlled: true,
                                        useSafeArea: true,

                                        backgroundColor: Colors.transparent,
                                        builder: (_) =>
                                            const FamilyChatScreen(),
                                      );
                                    },
                                    icon: const Icon(
                                      Icons.chat_bubble_outline,
                                      size: 24,
                                    ),
                                    label: const Text(
                                      'Message Family',
                                      style: TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: Colors.white,
                                      foregroundColor: ShieldColors.textBody,
                                      shape: RoundedRectangleBorder(
                                        borderRadius:
                                            ShieldDesign.roundedTwelve,
                                      ),
                                      elevation: 2,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 32),

                                // Family Status — BUG FIX: show name instead of role
                                Text(
                                  'FAMILY STATUS',
                                  style: Theme.of(context).textTheme.labelMedium
                                      ?.copyWith(
                                        fontWeight: FontWeight.bold,
                                        letterSpacing: 1.2,
                                      ),
                                ),
                                const SizedBox(height: 16),
                                StreamBuilder<List<Map<String, dynamic>>>(
                                  stream: safetyRepo.streamActiveMembers(
                                    profile.familyId,
                                  ),
                                  builder: (context, memberSnapshot) {
                                    if (!memberSnapshot.hasData &&
                                        !memberSnapshot.hasError &&
                                        !emergencyLoad &&
                                        !isCheckIn) {
                                      return const Center(
                                        child: CircularProgressIndicator(),
                                      );
                                    }
                                    final members = memberSnapshot.data ?? [];
                                    final parents = members
                                        .where(
                                          (m) =>
                                              m['role'] == 'leader' ||
                                              m['role'] == 'monitor',
                                        )
                                        .toList();

                                    if (parents.isEmpty) {
                                      return const Text('No parents online.');
                                    }

                                    return Column(
                                      children: parents
                                          .map(
                                            (member) => Padding(
                                              padding: const EdgeInsets.only(
                                                bottom: 12,
                                              ),
                                              child: ParentLocationRow(
                                                // FIX: Display name, not role
                                                name:
                                                    member['full_name'] ??
                                                    'Family Member',
                                                location: 'Active on Shield',
                                                // Assuming 'memberLoc' was intended to be this static string or derived elsewhere
                                                isOnline: true,
                                                // Assuming 'isOnline' was intended to be this static boolean or derived elsewhere
                                                avatarUrl:
                                                    member['avatar_url']
                                                        as String?,
                                              ),
                                            ),
                                          )
                                          .toList(),
                                    );
                                  },
                                ),
                                const SizedBox(height: 100),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              );
            },
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, st) => Center(child: Text('Error: $e')),
          ),
        ),
      ),
      // Elder-portal style anchored bottom bar
      bottomNavigationBar: Container(
        color: Colors.white,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Row(
              children: [
                // Large EMERGENCY button
                Expanded(
                  flex: 3,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 300),
                    height: 60,
                    child: ElevatedButton(
                      onPressed: _startSosCountdown,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _sosCountdownActive
                            ? Colors.orange
                            : ShieldColors.urgentRed,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: ShieldDesign.roundedTwelve,
                        ),
                        elevation: 6,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.warning_rounded, size: 20),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              _sosCountdownActive
                                  ? (_sosCountdown > 0
                                      ? 'CANCEL ($_sosCountdown)'
                                      : 'TRIGGERING...')
                                  : 'EMERGENCY',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14.5,
                                letterSpacing: 1,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // MENU button (command center)
                Expanded(
                  flex: 3,
                  child: SizedBox(
                    height: 60,
                    child: ElevatedButton(
                      onPressed: () {
                        print("dss");
                        showModalBottomSheet(
                          context: context,
                          isScrollControlled: true,
                          backgroundColor: Colors.transparent,
                          builder: (_) => CommandCenterSheet(),
                        );
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: ShieldColors.activeTeal,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: ShieldDesign.roundedTwelve,
                        ),
                        elevation: 4,
                      ),
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.grid_view_rounded, size: 20),
                          SizedBox(width: 2),
                          Text(
                            'MENU',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

DateTime? _getNextCheckinTime(Map<String, dynamic> schedule) {
  // An occurrence stays visible after it is due so the countdown can sit at
  // 00:00 and the "I'm OK / I need help" screen can open. Anything older than
  // a day is stale (the cron should have advanced it) and is skipped.
  final staleCutoff = DateTime.now().subtract(const Duration(hours: 24));

  // use next generated occurrence if available
  if (schedule['scheduled_at'] != null) {
    final next = DateTime.parse(schedule['scheduled_at']).toLocal();

    if (next.isBefore(staleCutoff)) {
      return null;
    }

    return next;
  }

  // fallback for old records
  final datePart = DateTime.parse(schedule['checkin_date']);

  final parts = schedule['checkin_time'].split(':');

  final hour = int.parse(parts[0]);

  final minute = int.parse(parts[1]);

  final checkin = DateTime(
    datePart.year,
    datePart.month,
    datePart.day,
    hour,
    minute,
  );

  if (checkin.isBefore(staleCutoff)) {
    return null;
  }

  return checkin;
}

class ParentLocationRow extends StatelessWidget {
  final String name;
  final String location;
  final bool isOnline;
  final String? avatarUrl;

  const ParentLocationRow({
    super.key,
    required this.name,
    required this.location,
    required this.isOnline,
    this.avatarUrl,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        CircleAvatar(
          radius: 24,
          backgroundColor: Colors.grey.shade200,
          backgroundImage: avatarUrl != null ? NetworkImage(avatarUrl!) : null,
          child: avatarUrl == null
              ? Icon(Icons.person, color: Colors.grey.shade400)
              : null,
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: ShieldColors.textBody,
                ),
              ),
              Row(
                children: [
                  Icon(
                    Icons.location_on_outlined,
                    size: 14,
                    color: Colors.grey.shade500,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    location,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Colors.grey.shade600,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Container(
          width: 12,
          height: 12,
          decoration: BoxDecoration(
            color: isOnline ? const Color(0xFF00E676) : Colors.grey,
            shape: BoxShape.circle,
          ),
        ),
      ],
    );
  }
}

class _NextCheckinCard extends ConsumerStatefulWidget {
  final DateTime nextCheckin;
  final profile;
  final String scheduleId;

  const _NextCheckinCard({
    super.key,
    required this.nextCheckin,
    required this.profile,
    required this.scheduleId,
  });

  @override
  ConsumerState<_NextCheckinCard> createState() => _NextCheckinCardState();
}

class _NextCheckinCardState extends ConsumerState<_NextCheckinCard> {
  bool isLoad = false;
  bool _sosCountdownActive = false;
  int _sosCountdown = 3;
  Timer? _sosTimer;

  // void _startSosCountdown() {
  //   if (_sosCountdownActive) {
  //     _sosTimer?.cancel();
  //     setState(() {
  //       _sosCountdownActive = false;
  //       _sosCountdown = 3;
  //     });
  //     return;
  //   }
  //
  //   setState(() {
  //     _sosCountdownActive = true;
  //     _sosCountdown = 3;
  //   });
  //
  //   _sosTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
  //     HapticFeedback.heavyImpact();
  //
  //     if (_sosCountdown <= 1) {
  //       timer.cancel();
  //       try {
  //         final profile = await ref.read(currentUserProfileProvider.future);
  //         if (profile == null) {
  //           debugPrint(
  //             '[SOS] Profile is null — user has no family_members row',
  //           );
  //           if (mounted) {
  //             setState(() {
  //               _sosCountdownActive = false;
  //               _sosCountdown = 3;
  //             });
  //             ScaffoldMessenger.of(context).showSnackBar(
  //               const SnackBar(
  //                 content: Text(
  //                   '⚠️ SOS FAILED: No family profile found. Please re-join a family first.',
  //                 ),
  //                 backgroundColor: Colors.orange,
  //                 duration: Duration(seconds: 5),
  //               ),
  //             );
  //           }
  //           return;
  //         }
  //
  //         await ref
  //             .read(safetyRepositoryProvider)
  //             .triggerSiren(
  //               profile.familyId,
  //               'Monitor initiated an emergency state',
  //             );
  //
  //         if (mounted) {
  //           setState(() {
  //             _sosCountdownActive = false;
  //             _sosCountdown = 3;
  //           });
  //           ScaffoldMessenger.of(context).showSnackBar(
  //             const SnackBar(
  //               content: Text('🚨 EMERGENCY ALERT SENT!'),
  //               backgroundColor: ShieldColors.urgentRed,
  //               duration: Duration(seconds: 5),
  //             ),
  //           );
  //           final safety = ref.invalidate(safetyRepositoryProvider);
  //         }
  //       } catch (e) {
  //         debugPrint('[SOS] triggerSiren failed: $e');
  //         if (mounted) {
  //           setState(() {
  //             _sosCountdownActive = false;
  //             _sosCountdown = 3;
  //           });
  //           ScaffoldMessenger.of(context).showSnackBar(
  //             SnackBar(
  //               content: Text('⚠️ SOS FAILED: $e'),
  //               backgroundColor: Colors.orange,
  //               duration: const Duration(seconds: 5),
  //             ),
  //           );
  //         }
  //       }
  //     } else {
  //       if (mounted) setState(() => _sosCountdown--);
  //     }
  //   });
  // }
  void _startSosCountdown() {
    if (isLoad) return;

    if (_sosCountdownActive) {
      _sosTimer?.cancel();
      setState(() {
        _sosCountdownActive = false;
        _sosCountdown = 3;
      });
      return;
    }

    setState(() {
      isLoad = true;
      _sosCountdownActive = true;
      _sosCountdown = 3;
    });

    _sosTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      HapticFeedback.heavyImpact();

      if (_sosCountdown <= 1) {
        timer.cancel();
        // Reset the button the instant the countdown ends so it never appears
        // frozen on "1" or "TRIGGERING..." while the alert is sent.
        if (mounted) {
          setState(() {
            _sosCountdownActive = false;
            _sosCountdown = 3;
          });
        }
        try {
          final profile = await ref.read(currentUserProfileProvider.future);
          if (profile == null) {
            debugPrint(
              '[SOS] Profile is null — user has no family_members row',
            );
            if (mounted) {
              setState(() {
                isLoad = false;

                _sosCountdownActive = false;
                _sosCountdown = 3;
              });
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    '⚠️ SOS FAILED: No family profile found. Please re-join a family first.',
                  ),
                  backgroundColor: Colors.orange,
                  duration: Duration(seconds: 5),
                ),
              );
            }
            return;
          }

          await ref
              .read(safetyRepositoryProvider)
              .triggerSiren(
                profile.familyId,
                'Student manually initiated an emergency state',
              );

          if (mounted) {
            setState(() {
              isLoad = false;

              _sosCountdownActive = false;
              _sosCountdown = 3;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('🚨 EMERGENCY ALERT SENT!'),
                backgroundColor: ShieldColors.urgentRed,
                duration: Duration(seconds: 5),
              ),
            );
            final members = await Supabase.instance.client
                .from('family_members')
                .select('user_id')
                .eq('family_id', profile.familyId);

            for (final m in members) {
              final targetUserId = m['user_id'];

              if (targetUserId == profile.userId) continue;

              try {
                await Supabase.instance.client.functions.invoke(
                  'push-router',
                  body: {
                    "target_user_id": targetUserId,
                    "title": "Emergency Alert",
                    "body": "${profile.fullName} triggered an emergency alert",
                    "action": "emergency",
                    "sound": "sos_sound",
                  },
                );
              } catch (e) {
                debugPrint("Push failed: $e");
              }
            }
          }
        } catch (e) {
          debugPrint('[SOS] triggerSiren failed: $e');
          if (mounted) {
            setState(() {
              isLoad = false;

              _sosCountdownActive = false;
              _sosCountdown = 3;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('⚠️ SOS FAILED: $e'),
                backgroundColor: Colors.orange,
                duration: const Duration(seconds: 5),
              ),
            );
          }
        }
      } else {
        if (mounted) setState(() => _sosCountdown--);
      }
    });
  }

  Future<void> _resolveDueSchedules(String userId) async {
    final nowUtc = DateTime.now().toUtc();

    final dueSchedules = await Supabase.instance.client
        .from('checkin_schedules')
        .select()
        .eq('assigned_user_id', userId)
        .eq('is_active', true)
        .eq('is_completed', false)
        .lte('scheduled_at', nowUtc.toIso8601String());

    for (final schedule in dueSchedules) {
      final recurrence = schedule['recurrence'] as String?;
      final isRecurring =
          recurrence == 'daily' ||
          recurrence == 'every_other_day' ||
          recurrence == 'weekly' ||
          recurrence == 'monthly';

      if (isRecurring) {
        DateTime nextDate = DateTime.parse(schedule['scheduled_at']).toUtc();

        DateTime nextOccurrence(DateTime from) {
          switch (recurrence) {
            case 'daily':
              return from.add(const Duration(days: 1));
            case 'every_other_day':
              return from.add(const Duration(days: 2));
            case 'weekly':
              final days = List<int>.from(schedule['days_of_week'] ?? []);
              if (days.isEmpty) {
                return from.add(const Duration(days: 7));
              }
              final currentDay = from.weekday % 7;
              int? found;
              for (final d in days) {
                if (d > currentDay) {
                  found = d;
                  break;
                }
              }
              found ??= days.first + 7;
              final diff = found - currentDay;
              return from.add(Duration(days: diff > 0 ? diff : 7));
            case 'monthly':
              return DateTime(
                from.year,
                from.month + 1,
                from.day,
                from.hour,
                from.minute,
              );
            default:
              return from.add(const Duration(days: 1));
          }
        }

        // One click clears all missed occurrences. Jump to the first
        // occurrence that is still in the future: today's time when it has
        // not passed yet, otherwise the next date and time.
        var guard = 0;
        do {
          nextDate = nextOccurrence(nextDate);
          guard++;
        } while (!nextDate.isAfter(nowUtc) && guard < 10000);

        await Supabase.instance.client
            .from('checkin_schedules')
            .update({
              'status': 'pending',
              'completed_at': DateTime.now().toIso8601String(),
              'scheduled_at': nextDate.toIso8601String(),
              'reminder_sent': false,
              'reminder_sent_at': null,
              'missed_alert_sent': false,
              'missed_alert_sent_at': null,
              'last_emergency_alert_at': null, // 🔑 stops the repeat loop
            })
            .eq('id', schedule['id']);
      } else {
        await Supabase.instance.client
            .from('checkin_schedules')
            .update({
              'is_completed': true,
              'completed_at': DateTime.now().toIso8601String(),
              'status': 'completed',
              'last_emergency_alert_at': null, // 🔑 stops the repeat loop
            })
            .eq('id', schedule['id']);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: Stream.periodic(const Duration(seconds: 1)),
      builder: (context, snapshot) {
        Duration diff = widget.nextCheckin.difference(DateTime.now());

        if (diff.isNegative) {
          diff = Duration.zero;
        }

        final hours = diff.inHours.toString().padLeft(2, '0');

        final mins = diff.inMinutes.remainder(60).toString().padLeft(2, '0');

        final secs = diff.inSeconds.remainder(60).toString().padLeft(2, '0');

        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 24, top: 24),
          padding: const EdgeInsets.all(15),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF00838F), Color(0xFF006064)],
            ),
            borderRadius: BorderRadius.circular(24),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.08),
                blurRadius: 10,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: const [
                  Icon(
                    Icons.check_circle_outline,
                    color: Colors.white,
                    size: 42,
                  ),
                  SizedBox(width: 10),
                  Text(
                    "Check In",
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 42,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 8),

              Text(
                textAlign: TextAlign.center,

                "Next Check In at ${DateFormat('dd MMM yyyy, hh:mm a').format(widget.nextCheckin)}",
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 18,
                  fontWeight: FontWeight.w500,
                ),
              ),

              const SizedBox(height: 8),

              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _timeBox(hours, "HRS"),
                  const SizedBox(width: 16),

                  const Text(
                    ":",
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 34,
                      fontWeight: FontWeight.bold,
                    ),
                  ),

                  const SizedBox(width: 16),

                  _timeBox(mins, "MINS"),

                  const SizedBox(width: 16),

                  const Text(
                    ":",
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 34,
                      fontWeight: FontWeight.bold,
                    ),
                  ),

                  const SizedBox(width: 16),

                  _timeBox(secs, "SECS"),
                ],
              ),

              const SizedBox(height: 10),

              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: const Color(0xFF006064),
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: isLoad ? null : _performCheckIn,
                  child: isLoad
                      ? SizedBox(
                          height: 25,
                          width: 25,
                          child: Center(child: CircularProgressIndicator()),
                        )
                      : const Text(
                          "CHECK IN NOW",
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _performCheckIn() async {
    if (isLoad) return;
    if (widget.profile == null) return;
    setState(() {
      isLoad = true;
    });
    try {
      int level =
          100; // Safe default for simulators and aggressive background iOS policies
      try {
        final battery = Battery();
        level = await battery.batteryLevel;
      } catch (e) {
        debugPrint(
          'Battery info not available over isolate, using default: $e',
        );
      }

      final defaultMsg = "Checked in from Current Location.";

      bool gpsSuccess = false;
      double lat = 0.0;
      double lng = 0.0;

      try {
        bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
        if (serviceEnabled) {
          LocationPermission permission = await Geolocator.checkPermission();
          if (permission == LocationPermission.denied) {
            permission = await Geolocator.requestPermission();
          }
          if (permission == LocationPermission.deniedForever) {
            setState(() {
              isLoad = false;
            });
            throw Exception(
              'Location permissions are permanently denied, we cannot request permissions. Please enable in Settings.',
            );
          }

          if (permission == LocationPermission.whileInUse ||
              permission == LocationPermission.always) {
            // First attempt: High accuracy, short timeout
            try {
              final position = await Geolocator.getCurrentPosition(
                locationSettings: const LocationSettings(
                  accuracy: LocationAccuracy.high,
                ),
                timeLimit: const Duration(seconds: 5),
              );
              lat = position.latitude;
              lng = position.longitude;
              gpsSuccess = true;
            } catch (_) {
              setState(() {
                isLoad = false;
              });
              // Fallback 1: Low accuracy (Cell tower/Wi-Fi), very fast
              try {
                final position = await Geolocator.getCurrentPosition(
                  locationSettings: const LocationSettings(
                    accuracy: LocationAccuracy.low,
                  ),
                  timeLimit: const Duration(seconds: 4),
                );
                lat = position.latitude;
                lng = position.longitude;
                gpsSuccess = true;
              } catch (_) {
                setState(() {
                  isLoad = false;
                });
                // Fallback 2: Last known position
                final lastPos = await Geolocator.getLastKnownPosition();
                if (lastPos != null) {
                  lat = lastPos.latitude;
                  lng = lastPos.longitude;
                  gpsSuccess = true;
                }
              }
            }
          }
        } else {
          setState(() {
            isLoad = false;
          });
          await Geolocator.openLocationSettings();
          throw Exception('GPS Location Services are disabled on this device.');
        }
      } catch (e) {
        setState(() {
          isLoad = false;
        });
        if (e is Exception && e.toString().contains('permanently denied') ||
            e.toString().contains('disabled')) {
          rethrow;
        }
      }
      final fullSchedule = await Supabase.instance.client
          .from('checkin_schedules')
          .select()
          .eq('id', widget.scheduleId)
          .single();

      final recurrence = fullSchedule['recurrence'] as String?;
      final scheduledAtUtc = DateTime.parse(
        fullSchedule['scheduled_at'],
      ).toUtc();
      final nowUtc = DateTime.now().toUtc();

      print("🕐 nowUtc: $nowUtc");
      print("🕐 scheduledAtUtc: $scheduledAtUtc");
      print(
        "🕐 diff: ${scheduledAtUtc.difference(nowUtc).inMinutes} mins away",
      );
      _resolveDueSchedules(widget.profile.userId);
      // ── Within 5 min early window? ───────────────────────────────────
      final isWithin5MinEarly =
          nowUtc.isAfter(scheduledAtUtc.subtract(const Duration(minutes: 5))) &&
          nowUtc.isBefore(scheduledAtUtc.add(const Duration(minutes: 1)));

      final isRecurring =
          isWithin5MinEarly &&
          (recurrence == 'daily' ||
              recurrence == 'every_other_day' ||
              recurrence == 'weekly' ||
              recurrence == 'monthly');

      // ── Insert check_in ──────────────────────────────────────────────
      await Supabase.instance.client.from('check_ins').insert({
        'family_id': widget.profile.familyId,
        'user_id': widget.profile.userId,
        'latitude': lat,
        'longitude': lng,
        'status_message': isWithin5MinEarly
            ? "Scheduled check-in completed"
            : "Manual check-in",
      });

      // ── Insert well_event ────────────────────────────────────────────
      await logWellEvent(Supabase.instance.client, {
        'family_id': widget.profile.familyId,
        'user_id': widget.profile.userId,
        'user_name': widget.profile.fullName,
        'event_type': 'check_in',
        'title': isWithin5MinEarly ? 'Scheduled Check-in' : 'Manual Check-in',
        'description': isWithin5MinEarly
            ? 'Scheduled check-in completed'
            : 'Manual check-in outside schedule window',
        'latitude': lat,
        'longitude': lng,
        'battery_level': level,
      });

      // ── Compute next date if recurring ───────────────────────────────
      // ❌ DELETE the old `final schedule = ...` fetch here — REMOVE IT
      // ❌ DELETE the second `fullSchedule` fetch inside if(isRecurring) — REMOVE IT

      DateTime? nextDate;

      if (isRecurring) {
        nextDate = scheduledAtUtc; // ✅ reuse already fetched value

        switch (recurrence) {
          // continues below...
          case 'daily':
            nextDate = nextDate.add(const Duration(days: 1));
            break;

          case 'every_other_day':
            nextDate = nextDate.add(const Duration(days: 2));
            break;

          case 'weekly':
            final days = List<int>.from(fullSchedule['days_of_week'] ?? []);

            if (days.isEmpty) {
              nextDate = nextDate.add(const Duration(days: 7));
            } else {
              final currentDay = nextDate.weekday % 7;

              int? found;

              for (final d in days) {
                if (d > currentDay) {
                  found = d;
                  break;
                }
              }

              found ??= days.first + 7;

              nextDate = nextDate.add(Duration(days: found - currentDay));
            }

            break;

          case 'monthly':
            nextDate = DateTime(
              nextDate.year,
              nextDate.month + 1,
              nextDate.day,
              nextDate.hour,
              nextDate.minute,
            );
            break;
        }
      }

      await Supabase.instance.client
          .from('checkin_schedules')
          .update(
            isRecurring
                ? {
                    'status': 'pending',
                    'completed_at': DateTime.now().toIso8601String(),
                    'scheduled_at': nextDate!.toIso8601String(),
                    'reminder_sent': false,
                    'reminder_sent_at': null,
                    // A late check-in must not mute the next occurrence.
                    'missed_alert_sent': false,
                    'missed_alert_sent_at': null,
                    'last_emergency_alert_at': null,
                  }
                : isWithin5MinEarly
                ? {
                    'is_completed': true,
                    'completed_at': DateTime.now().toIso8601String(),
                    'status': 'completed',
                  }
                : {
                    // ✅ Manual check-in — just log the time, keep status as-is
                    'completed_at': DateTime.now().toIso8601String(),
                  },
          )
          .eq('id', widget.scheduleId);
      if (!mounted) return;

      setState(() {
        isLoad = false;
      });
      // Full-screen confirmation first: the elderly user must see clearly
      // that the check-in is done before the push work continues.
      showCheckInSuccess(context);
      ref.invalidate(safetyRepositoryProvider);

      final profile = await ref.read(currentUserProfileProvider.future);
      if (profile == null) throw Exception('No profile');
      final response =
          await Supabase.instance.client.from('live_locations').upsert({
            'user_id': profile.userId,
            'family_id': profile.familyId,
            'user_name': profile.fullName,
            'role': profile.role,
            'latitude': lat,
            'longitude': lng,
            'battery_level': level,
            'updated_at': DateTime.now().toIso8601String(),
          }, onConflict: 'user_id').select();
      final members = await Supabase.instance.client
          .from('family_members')
          .select('user_id, role')
          .eq('family_id', profile.familyId);

      for (final m in members) {
        final targetUserId = m['user_id'];

        if (targetUserId == profile.userId ||
            (m['role'] != "leader" && m['role'] != "monitor")) {
          continue;
        }
        try {
          await Supabase.instance.client.functions.invoke(
            'push-router',
            body: {
              "target_user_id": targetUserId,
              "title": "Check-In",
              "body": "${profile.fullName ?? 'Someone'}: Checked in just now",
              "action": "check_in",
            },
          );
          setState(() {
            isLoad = false;
          });
        } catch (e) {
          print("Push failed: $e");
        }
      }
    } catch (e) {
      debugPrint('Check-in failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Check-in failed. Please try again.'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } finally {
      if (mounted && isLoad) {
        setState(() {
          isLoad = false;
        });
      }
    }
  }

  Widget _timeBox(String value, String label) {
    return Column(
      children: [
        Text(
          value,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 40,
            fontWeight: FontWeight.bold,
          ),
        ),

        const SizedBox(height: 4),

        Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
          ),
        ),
      ],
    );
  }
}

//
// class StudentDashboard extends ConsumerStatefulWidget {
//   const StudentDashboard({super.key});
//
//   @override
//   ConsumerState<StudentDashboard> createState() => _StudentDashboardState();
// }
//
// class _StudentDashboardState extends ConsumerState<StudentDashboard> {
//   bool _sosCountdownActive = false;
//   int _sosCountdown = 3;
//   Timer? _sosTimer;
//   Stream<List<Map<String, dynamic>>>? _safeZonesStream;
//   Stream<List<Map<String, dynamic>>>? _activeMembersStream;
//   StreamController<List<Map<String, dynamic>>>? _membersController;
//   StreamController<List<Map<String, dynamic>>>? _zonesController;
//   String? _lastFamilyId;
//   StreamSubscription? _membersSub;
//   StreamSubscription? _zonesSub;
//
//   @override
//   void initState() {
//     initializeFCM();
//     super.initState();
//   }
//
//   void _initStreams(String familyId) {
//     if (_lastFamilyId == familyId) return;
//     _lastFamilyId = familyId;
//
//     // Cancel old subscriptions
//     _membersSub?.cancel();
//     _zonesSub?.cancel();
//     _membersController?.close();
//     _zonesController?.close();
//
//     // Create fresh broadcast controllers
//     _membersController =
//     StreamController<List<Map<String, dynamic>>>.broadcast();
//     _zonesController = StreamController<List<Map<String, dynamic>>>.broadcast();
//
//     final toolsRepo = ref.read(toolsRepositoryProvider);
//     final safetyRepo = ref.read(safetyRepositoryProvider);
//
//     // Pipe Supabase stream into our controller
//     _zonesSub = toolsRepo.streamSafeZones(familyId).listen((data) {
//       if (!(_zonesController?.isClosed ?? true)) {
//         _zonesController?.add(data);
//       }
//     }, onError: (e) => debugPrint('[Zones] Stream error: $e'));
//
//     _membersSub = safetyRepo.streamActiveMembers(familyId).listen((data) {
//       if (!(_membersController?.isClosed ?? true)) {
//         _membersController?.add(data);
//       }
//     }, onError: (e) => debugPrint('[Members] Stream error: $e'));
//   }
// @override
//   // void didChangeDependencies() {
//   //   super.didChangeDependencies();
//   //   if (_safeZonesStream == null) {
//   //     final toolsRepo = ref.read(toolsRepositoryProvider);
//   //     final safetyRepo = ref.read(safetyRepositoryProvider);
//   //     final profile = ref.read(currentUserProfileProvider).value;
//   //     if (profile != null) {
//   //       _safeZonesStream = toolsRepo
//   //           .streamSafeZones(profile.familyId)
//   //           .asBroadcastStream();
//   //       _activeMembersStream = safetyRepo
//   //           .streamActiveMembers(profile.familyId)
//   //           .asBroadcastStream();
//   //     }
//   //   }
//   // }
//
//   void initializeFCM() async {
//     await PushNotificationService.initialize();
//     // WidgetsBinding.instance.addPostFrameCallback((_) {
//     //   if (_safeZonesStream == null) {
//     //     final toolsRepo = ref.read(toolsRepositoryProvider);
//     //     final safetyRepo = ref.read(safetyRepositoryProvider);
//     //     final profile = ref.read(currentUserProfileProvider).value;
//     //     if (profile != null) {
//     //       _safeZonesStream = toolsRepo
//     //           .streamSafeZones(profile.familyId)
//     //           .asBroadcastStream();
//     //       _activeMembersStream = safetyRepo
//     //           .streamActiveMembers(profile.familyId)
//     //           .asBroadcastStream();
//     //     }
//     //   }
//     // });
//   }
//
//   @override
//   void dispose() {
//     _sosTimer?.cancel();
//     _membersSub?.cancel();
//     _zonesSub?.cancel();
//     _membersController?.close();
//     _zonesController?.close();
//     super.dispose();
//   }
//
//   void _startSosCountdown() {
//     if (_sosCountdownActive) {
//       _sosTimer?.cancel();
//       setState(() {
//         _sosCountdownActive = false;
//         _sosCountdown = 3;
//       });
//       return;
//     }
//
//     setState(() {
//       _sosCountdownActive = true;
//       _sosCountdown = 3;
//     });
//
//     _sosTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
//       HapticFeedback.heavyImpact();
//
//       if (_sosCountdown <= 1) {
//         timer.cancel();
//         try {
//           final profile = await ref.read(currentUserProfileProvider.future);
//           if (profile == null) {
//             debugPrint(
//               '[SOS] Profile is null — user has no family_members row',
//             );
//             if (mounted) {
//               setState(() {
//                 _sosCountdownActive = false;
//                 _sosCountdown = 3;
//               });
//               ScaffoldMessenger.of(context).showSnackBar(
//                 const SnackBar(
//                   content: Text(
//                     '⚠️ SOS FAILED: No family profile found. Please re-join a family first.',
//                   ),
//                   backgroundColor: Colors.orange,
//                   duration: Duration(seconds: 5),
//                 ),
//               );
//             }
//             return;
//           }
//
//           await ref
//               .read(safetyRepositoryProvider)
//               .triggerSiren(
//             profile.familyId,
//             'Minor pressed Emergency SOS (5s countdown completed)',
//           );
//
//           if (mounted) {
//             setState(() {
//               _sosCountdownActive = false;
//               _sosCountdown = 3;
//             });
//             ScaffoldMessenger.of(context).showSnackBar(
//               const SnackBar(
//                 content: Text('🚨 EMERGENCY ALERT SENT!'),
//                 backgroundColor: ShieldColors.urgentRed,
//                 duration: Duration(seconds: 5),
//               ),
//             );
//           }
//         } catch (e) {
//           debugPrint('[SOS] triggerSiren failed: $e');
//           if (mounted) {
//             setState(() {
//               _sosCountdownActive = false;
//               _sosCountdown = 3;
//             });
//             ScaffoldMessenger.of(context).showSnackBar(
//               SnackBar(
//                 content: Text('⚠️ SOS FAILED: $e'),
//                 backgroundColor: Colors.orange,
//                 duration: const Duration(seconds: 5),
//               ),
//             );
//           }
//         }
//       } else {
//         if (mounted) setState(() => _sosCountdown--);
//       }
//     });
//   }
//
//   @override
//   Widget build(BuildContext context) {
//     final profileAsync = ref.watch(currentUserProfileProvider);
//     final medicationsAsync = ref.watch(familyMedicationsProvider);
//
//     return Scaffold(
//       backgroundColor: ShieldColors.activeTeal,
//       body: SafeArea(
//         child: profileAsync.when(
//           data: (profile) {
//             if (profile == null) {
//               return const Center(child: Text('No profile found.'));
//             }
//             _initStreams(profile.familyId);
//             // final toolsRepo = ref.watch(toolsRepositoryProvider);
//             // final safetyRepo = ref.watch(safetyRepositoryProvider);
//
//             return Column(
//               children: [
//                 Container(
//                   padding: EdgeInsets.symmetric(horizontal: 18),
//                   margin: EdgeInsets.symmetric(vertical: 10),
//                   child: Row(
//                     children: [
//                       Image.asset('assets/logo.png', height: 40, width: 40),
//                       SizedBox(width: 6),
//                       Text(
//                         "Well-Check",
//                         style: Theme.of(context).textTheme.headlineSmall
//                             ?.copyWith(
//                           color: ShieldColors.backgroundWhite,
//                           fontWeight: FontWeight.bold,
//                           fontSize: 16,
//                         ),
//                       ),
//                       Spacer(),
//                       GestureDetector(
//                         onTap: () {
//                           showModalBottomSheet(
//                             context: context,
//                             isScrollControlled: true,
//                             backgroundColor: Colors.transparent,
//                             builder: (_) => const ProfileSettingsView(),
//                           );
//                         },
//                         child: Container(
//                           width: 52,
//                           height: 52,
//                           decoration: BoxDecoration(
//                             shape: BoxShape.circle,
//                             color: Colors.grey.shade300,
//                             border: Border.all(color: Colors.white, width: 2),
//                           ),
//                           child: profile.avatarUrl != null
//                               ? ClipRRect(
//                             borderRadius: BorderRadius.circular(26),
//                             child: Image.network(
//                               profile.avatarUrl!,
//                               fit: BoxFit.cover,
//                             ),
//                           )
//                               : const Icon(Icons.person, color: Colors.grey),
//                         ),
//                       ),
//                     ],
//                   ),
//                 ),
//                 SizedBox(height: 6),
//                 Container(
//                   padding: EdgeInsets.symmetric(horizontal: 18, vertical: 27),
//                   decoration: BoxDecoration(
//                     color: ShieldColors.softMint,
//
//                     borderRadius: BorderRadius.only(
//                       topLeft: Radius.circular(24),
//                       topRight: Radius.circular(24),
//                     ),
//                   ),
//                   child: Row(
//                     mainAxisAlignment: MainAxisAlignment.spaceBetween,
//                     children: [
//                       Expanded(
//                         child: Column(
//                           crossAxisAlignment: CrossAxisAlignment.start,
//                           children: [
//                             Text(
//                               'Hi, ${profile.fullName?.split(' ').first ?? 'there'}!',
//                               style: Theme.of(context).textTheme.headlineMedium
//                                   ?.copyWith(
//                                 fontWeight: FontWeight.bold,
//                                 color: ShieldColors.textBody,
//                               ),
//                               maxLines: 1,
//                               overflow: TextOverflow.ellipsis,
//                             ),
//                             const SizedBox(height: 4),
//                             Text(
//                               "You're safe & connected",
//                               style: Theme.of(context).textTheme.bodyLarge
//                                   ?.copyWith(color: ShieldColors.textLabel),
//                             ),
//                           ],
//                         ),
//                       ),
//
//                       // Profile avatar — taps to open ProfileSettingsView
//                     ],
//                   ),
//                 ),
//                 Expanded(
//                   child: Container(
//                     decoration: BoxDecoration(color: ShieldColors.softMint),
//                     child: ListView(
//                       padding: const EdgeInsets.symmetric(horizontal: 18.0),
//                       children: [
//                         // Header
//                         const SizedBox(height: 10),
//
//                         const PendingActionsCard(),
//                         const SizedBox(height: 24),
//
//                         medicationsAsync.when(
//                           data: (medications) {
//                             final activeMeds = medications
//                                 .where(
//                                   (m) =>
//                               m.isActive &&
//                                   m.assignedTo == profile.userId,
//                             )
//                                 .toList();
//
//                             if (activeMeds.isEmpty) {
//                               return const SizedBox.shrink();
//                             }
//
//                             return Container(
//                               margin: const EdgeInsets.only(bottom: 18),
//                               padding: const EdgeInsets.all(16),
//                               decoration: BoxDecoration(
//                                 color: Colors.white,
//                                 borderRadius: BorderRadius.circular(20),
//                                 boxShadow: [
//                                   BoxShadow(
//                                     color: Colors.black.withValues(alpha: 0.04),
//                                     blurRadius: 10,
//                                     offset: const Offset(0, 4),
//                                   ),
//                                 ],
//                               ),
//                               child: Column(
//                                 crossAxisAlignment: CrossAxisAlignment.start,
//                                 children: [
//                                   Text(
//                                     'MEDICATION MONITOR',
//                                     style: Theme.of(context)
//                                         .textTheme
//                                         .labelMedium
//                                         ?.copyWith(
//                                       color: ShieldColors.textLabel,
//                                       fontWeight: FontWeight.bold,
//                                       letterSpacing: 1.2,
//                                     ),
//                                   ),
//
//                                   const SizedBox(height: 14),
//
//                                   ...activeM    SizedBox(
//                                                                   height: 5,
//                                                                 ),
//
//                                                                 RichText(
//                                                                   text: TextSpan(
//                                                                     style: TextStyle(
//                                                                       color: Colors
//                                                                           .blueGrey,
//                                                                       fontSize:
//                                                                           12,
//                                                                       fontWeight:
//                                                                           FontWeight
//                                                                               .w500,
//                                                                     ),
//                                                                     children: [
//                                                                       TextSpan(
//                                                                         text:
//                                                                             'Prescribing doctor: ',
//                                                                       ),
//                                                                       TextSpan(
//                                                                         text: med
//                                                                             .doctor,
//                                                                         style: TextStyle(
//                                                                           fontWeight:
//                                                                               FontWeight.bold,
//                                                                         ),
//                                                                       ),
//                                                                     ],
//                                                                   ),
//                                                                 ),
//                                                                 SizedBox(
//                                                                   height: 5,
//                                                                 ),
//                                                                 RichText(
//                                                                   text: TextSpan(
//                                                                     style: TextStyle(
//                                                                       color: Colors
//                                                                           .blueGrey,
//                                                                       fontSize:
//                                                                           12,
//                                                                       fontWeight:
//                                                                           FontWeight
//                                                                               .w500,
//                                                                     ),
//                                                                     children: [
//                                                                       TextSpan(
//                                                                         text:
//                                                                             'Instruction: ',
//                                                                       ),
//                                                                       TextSpan(
//                                                                         text: med
//                                                                             .instructions,
//                                                                         style: TextStyle(
//                                                                           fontWeight:
//                                                                               FontWeight.bold,
//                                                                         ),
//                                                                       ),
//                                                                     ],
//                                                                   ),
//                                                                 ),
//                                                                 SizedBox(
//                                                                   height: 5,
//                                                                 ),.map((med) {
//                                     // final nextDose = med.nextDoseToday;
//                                     DateTime? nextDose;
//
//                                     if (med.scheduleTimes.isNotEmpty) {
//                                       final now = DateTime.now();
//
//                                       final upcomingDoses = <DateTime>[];
//
//                                       final startDate = med.startDate ?? now;
//
//                                       for (final time in med.scheduleTimes) {
//                                         try {
//                                           final parts = time.split(':');
//
//                                           final hour = int.parse(parts[0]);
//                                           final minute = int.parse(parts[1]);
//
//                                           DateTime doseTime = DateTime(
//                                             now.year,
//                                             now.month,
//                                             now.day,
//                                             hour,
//                                             minute,
//                                           );
//
//                                           final frequency = med.frequency
//                                               .toLowerCase();
//
//                                           // DAILY
//                                           if (frequency.contains('daily')) {
//                                             if (doseTime.isBefore(now)) {
//                                               doseTime = doseTime.add(
//                                                 const Duration(days: 1),
//                                               );
//                                             }
//                                           }
//                                           // EVERY OTHER DAY
//                                           else if (frequency.contains(
//                                             'every other',
//                                           )) {
//                                             final daysSinceStart = now
//                                                 .difference(startDate)
//                                                 .inDays;
//
//                                             final shouldTakeToday =
//                                                 daysSinceStart % 2 == 0;
//
//                                             if (!shouldTakeToday ||
//                                                 doseTime.isBefore(now)) {
//                                               doseTime = doseTime.add(
//                                                 const Duration(days: 1),
//                                               );
//
//                                               while (doseTime
//                                                   .difference(startDate)
//                                                   .inDays %
//                                                   2 !=
//                                                   0) {
//                                                 doseTime = doseTime.add(
//                                                   const Duration(days: 1),
//                                                 );
//                                               }
//                                             }
//                                           }
//                                           // WEEKLY
//                                           else if (frequency.contains(
//                                             'weekly',
//                                           )) {
//                                             doseTime = DateTime(
//                                               now.year,
//                                               now.month,
//                                               now.day,
//                                               hour,
//                                               minute,
//                                             );
//
//                                             while (doseTime.weekday !=
//                                                 startDate.weekday ||
//                                                 doseTime.isBefore(now)) {
//                                               doseTime = doseTime.add(
//                                                 const Duration(days: 1),
//                                               );
//                                             }
//                                           }
//                                           // MONTHLY
//                                           else if (frequency.contains(
//                                             'monthly',
//                                           )) {
//                                             doseTime = DateTime(
//                                               now.year,
//                                               now.month,
//                                               startDate.day,
//                                               hour,
//                                               minute,
//                                             );
//
//                                             if (doseTime.isBefore(now)) {
//                                               doseTime = DateTime(
//                                                 now.year,
//                                                 now.month + 1,
//                                                 startDate.day,
//                                                 hour,
//                                                 minute,
//                                               );
//                                             }
//                                           }
//                                           // AS NEEDED
//                                           else if (frequency.contains(
//                                             'as needed',
//                                           )) {
//                                             continue;
//                                           }
//
//                                           upcomingDoses.add(doseTime);
//                                         } catch (e) {
//                                           debugPrint("Dose parse error: $e");
//                                         }
//                                       }
//
//                                       upcomingDoses.sort();
//
//                                       if (upcomingDoses.isNotEmpty) {
//                                         nextDose = upcomingDoses.first;
//                                       }
//                                     }
//                                     String countdownText = 'No upcoming dose';
//                                     Color statusColor = Colors.grey;
//
//                                     Duration? diff;
//
//                                     if (nextDose != null) {
//                                       diff = nextDose.difference(
//                                         DateTime.now(),
//                                       );
//                                     }
//                                     countdownText =
//                                     '${diff?.inHours}h ${diff?.inMinutes.remainder(60)}m ${diff?.inSeconds.remainder(60)}s';
//                                     return Container(
//                                       margin: const EdgeInsets.only(bottom: 12),
//                                       padding: const EdgeInsets.all(14),
//                                       decoration: BoxDecoration(
//                                         color: Colors.grey.shade50,
//                                         borderRadius: BorderRadius.circular(16),
//                                         border: Border.all(
//                                           color: statusColor.withValues(
//                                             alpha: 0.2,
//                                           ),
//                                         ),
//                                       ),
//                                       child: Row(
//                                         mainAxisAlignment:
//                                         MainAxisAlignment.spaceBetween,
//                                         children: [
//                                           Container(
//                                             // padding: const EdgeInsets.all(10),
//                                             decoration: BoxDecoration(
//                                               color: statusColor.withValues(
//                                                 alpha: 0.12,
//                                               ),
//                                               shape: BoxShape.circle,
//                                             ),
//                                             child: Icon(
//                                               Icons.add_box,
//                                               color: Colors.purple,
//                                               size: 28,
//                                             ),
//                                           ),
//
//                                           const SizedBox(width: 12),
//
//                                           Expanded(
//                                             child: Row(
//                                               children: [
//                                                 Expanded(
//                                                   child: Column(
//                                                     crossAxisAlignment:
//                                                     CrossAxisAlignment
//                                                         .start,
//                                                     children: [
//                                                       Text(
//                                                         med.medicationName,
//                                                         style: const TextStyle(
//                                                           fontWeight:
//                                                           FontWeight.bold,
//                                                           fontSize: 15,
//                                                         ),
//                                                       ),
//
//                                                       const SizedBox(height: 4),
//
//                                                       Text(
//                                                         '${med.dosage} • ${med.scheduleSummary}',
//                                                         style: TextStyle(
//                                                           color: Colors
//                                                               .grey
//                                                               .shade700,
//                                                           fontSize: 12,
//                                                         ),
//                                                       ),
//
//                                                       const SizedBox(height: 6),
//
//                                                       // if (nextDose !=
//                                                       //     null) ...[
//                                                       //   const SizedBox(
//                                                       //     height: 4,
//                                                       //   ),
//                                                       //
//                                                       //   Text(
//                                                       //     'At ${DateFormat.jm().format(nextDose)}',
//                                                       //     style: TextStyle(
//                                                       //       color: Colors
//                                                       //           .grey
//                                                       //           .shade600,
//                                                       //       fontSize: 11,
//                                                       //     ),
//                                                       //   ),
//                                                       // ],
//                                                     ],
//                                                   ),
//                                                 ),
//                                                 Expanded(
//                                                   child: Column(
//                                                     crossAxisAlignment:
//                                                     CrossAxisAlignment.end,
//                                                     mainAxisAlignment:
//                                                     MainAxisAlignment.end,
//                                                     children: [
//                                                       Row(
//                                                         mainAxisAlignment:
//                                                         MainAxisAlignment
//                                                             .end,
//                                                         children: [
//                                                           if (nextDose != null)
//                                                             TweenAnimationBuilder<
//                                                                 double
//                                                             >(
//                                                               tween: Tween<double>(
//                                                                 begin: nextDose!
//                                                                     .difference(
//                                                                   DateTime.now(),
//                                                                 )
//                                                                     .inSeconds
//                                                                     .toDouble(),
//                                                                 end: 0,
//                                                               ),
//                                                               duration: nextDose!
//                                                                   .difference(
//                                                                 DateTime.now(),
//                                                               ),
//                                                               builder:
//                                                                   (
//                                                                   context,
//                                                                   value,
//                                                                   child,
//                                                                   ) {
//                                                                 final diff =
//                                                                 Duration(
//                                                                   seconds:
//                                                                   value.toInt(),
//                                                                 );
//
//                                                                 if (diff.isNegative ||
//                                                                     diff.inSeconds <=
//                                                                         0) {
//                                                                   return const Text(
//                                                                     "Time Reached",
//                                                                     style: TextStyle(
//                                                                       color:
//                                                                       Colors.red,
//                                                                       fontWeight:
//                                                                       FontWeight.bold,
//                                                                     ),
//                                                                   );
//                                                                 }
//
//                                                                 final hours =
//                                                                     diff.inHours;
//                                                                 final mins = diff
//                                                                     .inMinutes
//                                                                     .remainder(
//                                                                   60,
//                                                                 );
//                                                                 final secs = diff
//                                                                     .inSeconds
//                                                                     .remainder(
//                                                                   60,
//                                                                 );
//
//                                                                 final text =
//                                                                     '${hours.toString().padLeft(2, '0')}h '
//                                                                     '${mins.toString().padLeft(2, '0')}m '
//                                                                     '${secs.toString().padLeft(2, '0')}s';
//
//                                                                 return Text(
//                                                                   text,
//                                                                   style: TextStyle(
//                                                                     color: ShieldColors
//                                                                         .activeTeal,
//                                                                     fontWeight:
//                                                                     FontWeight.w600,
//                                                                     fontSize:
//                                                                     12,
//                                                                   ),
//                                                                 );
//                                                               },
//                                                             ),
//                                                         ],
//                                                       ),
//                                                       Text(
//                                                         "Until Next Dose",
//                                                         style: TextStyle(
//                                                           fontSize: 12,
//                                                           fontWeight:
//                                                           FontWeight.bold,
//                                                           color: ShieldColors
//                                                               .activeTeal,
//                                                         ),
//                                                       ),
//                                                     ],
//                                                   ),
//                                                 ),
//                                               ],
//                                             ),
//                                           ),
//                                         ],
//                                       ),
//                                     );
//                                   }),
//                                 ],
//                               ),
//                             );
//                           },
//                           loading: () => const Center(
//                             child: Padding(
//                               padding: EdgeInsets.all(20),
//                               child: CircularProgressIndicator(),
//                             ),
//                           ),
//                           error: (e, st) => const SizedBox.shrink(),
//                         ),
//                         const SizedBox(height: 24),
//
//                         // Safe Zones Status
//                         Text(
//                           'YOUR SAFE ZONES',
//                           style: Theme.of(context).textTheme.labelMedium
//                               ?.copyWith(
//                             fontWeight: FontWeight.bold,
//                             letterSpacing: 1.2,
//                           ),
//                         ),
//                         const SizedBox(height: 16),
//                         StreamBuilder<List<Map<String, dynamic>>>(
//                           stream: _zonesController?.stream,
//                           builder: (context, snapshot) {
//                             if (snapshot.connectionState ==
//                                 ConnectionState.waiting) {
//                               return const Center(
//                                 child: CircularProgressIndicator(),
//                               );
//                             }
//                             final zones = snapshot.data ?? [];
//
//                             if (zones.isEmpty) {
//                               return Container(
//                                 height: 120,
//                                 alignment: Alignment.center,
//                                 decoration: BoxDecoration(
//                                   color: Colors.grey.shade200,
//                                   borderRadius: ShieldDesign.roundedTwelve,
//                                 ),
//                                 child: const Text('No Safe Zones Configured'),
//                               );
//                             }
//
//                             return Column(
//                               children: zones.map((zone) {
//                                 bool isInside =
//                                     zone['name']
//                                         .toString()
//                                         .toLowerCase()
//                                         .contains('school') ||
//                                         zone['name']
//                                             .toString()
//                                             .toLowerCase()
//                                             .contains('home');
//
//                                 return Container(
//                                   margin: const EdgeInsets.only(bottom: 12),
//                                   decoration: BoxDecoration(
//                                     color: isInside
//                                         ? ShieldColors.safeZoneGreen.withValues(
//                                       alpha: 0.1,
//                                     )
//                                         : Colors.white,
//                                     borderRadius: ShieldDesign.roundedTwelve,
//                                     border: Border.all(
//                                       color: isInside
//                                           ? ShieldColors.safeZoneGreen
//                                           : Colors.grey.shade300,
//                                     ),
//                                   ),
//                                   child: ListTile(
//                                     leading: Icon(
//                                       Icons.location_on,
//                                       color: isInside
//                                           ? ShieldColors.safeZoneGreen
//                                           : Colors.grey,
//                                     ),
//                                     title: Text(
//                                       zone['name'],
//                                       style: const TextStyle(
//                                         fontWeight: FontWeight.bold,
//                                         color: ShieldColors.textBody,
//                                       ),
//                                     ),
//                                     subtitle: Text(
//                                       'Radius: ${zone['radius_meters']}m',
//                                     ),
//                                     trailing: isInside
//                                         ? const Chip(
//                                       label: Text('ACTIVE'),
//                                       backgroundColor:
//                                       ShieldColors.safeZoneGreen,
//                                       labelStyle: TextStyle(
//                                         color: Colors.white,
//                                         fontSize: 10,
//                                       ),
//                                     )
//                                         : const Text(
//                                       'Away',
//                                       style: TextStyle(
//                                         color: Colors.grey,
//                                       ),
//                                     ),
//                                   ),
//                                 );
//                               }).toList(),
//                             );
//                           },
//                         ),
//                         const SizedBox(height: 24),
//
//                         // Action Buttons
//                         SizedBox(
//                           width: double.infinity,
//                           height: 56,
//                           child: ElevatedButton.icon(
//                             onPressed: () async {
//                               // Fetch real GPS
//                               double lat = 0.0;
//                               double lng = 0.0;
//                               bool gpsSuccess = false;
//                               try {
//                                 LocationPermission perm =
//                                 await Geolocator.checkPermission();
//                                 print(perm);
//                                 if (perm == LocationPermission.denied) {
//                                   perm = await Geolocator.requestPermission();
//                                   print(perm);
//                                   print("adds");
//                                 } else if (perm ==
//                                     LocationPermission.deniedForever) {
//                                   print("openLocationSettings");
//
//                                   await Geolocator.openLocationSettings();
//                                 }
//                                 if (perm != LocationPermission.denied &&
//                                     perm != LocationPermission.deniedForever) {
//                                   final pos =
//                                   await Geolocator.getCurrentPosition(
//                                     desiredAccuracy:
//                                     LocationAccuracy.medium,
//                                     timeLimit: const Duration(seconds: 8),
//                                   );
//                                   lat = pos.latitude;
//                                   lng = pos.longitude;
//                                   gpsSuccess = true;
//                                 }
//                               } catch (e) {
//                                 print("fdfdf");
//                                 // fallback to last known if timeout
//                                 try {
//                                   final lastPos =
//                                   await Geolocator.getLastKnownPosition();
//                                   if (lastPos != null) {
//                                     lat = lastPos.latitude;
//                                     lng = lastPos.longitude;
//                                     gpsSuccess = true;
//                                   }
//                                 } catch (_) {}
//                               }
//                               int level =
//                               100; // Safe default for simulators and aggressive background iOS policies
//                               try {
//                                 final battery = Battery();
//                                 level = await battery.batteryLevel;
//                               } catch (e) {
//                                 debugPrint(
//                                   'Battery info not available over isolate, using default: $e',
//                                 );
//                               }
//                               final safetyRepo = ref.read(
//                                 safetyRepositoryProvider,
//                               );
//
//                               await safetyRepo.submitPulse(
//                                 familyId: profile.familyId,
//                                 latitude: lat,
//                                 longitude: lng,
//                                 batteryLevel: level,
//                                 //userName: profile.fullName??"",
//                                 type: 'check_in',
//                               );
//                               if (context.mounted) {
//                                 ScaffoldMessenger.of(context).showSnackBar(
//                                   SnackBar(
//                                     content: Text(
//                                       gpsSuccess
//                                           ? 'Checked in successfully!'
//                                           : 'Checked in (GPS unavailable)',
//                                     ),
//                                     backgroundColor: gpsSuccess
//                                         ? ShieldColors.safeZoneGreen
//                                         : Colors.orange,
//                                   ),
//                                 );
//                               }
//                             },
//                             icon: const Icon(
//                               Icons.check_circle_outline,
//                               size: 24,
//                             ),
//                             label: const Text(
//                               'Check In',
//                               style: TextStyle(
//                                 fontSize: 17,
//                                 fontWeight: FontWeight.bold,
//                               ),
//                             ),
//                             style: ElevatedButton.styleFrom(
//                               backgroundColor: ShieldColors.activeTeal,
//                               foregroundColor: Colors.white,
//                               shape: RoundedRectangleBorder(
//                                 borderRadius: ShieldDesign.roundedTwelve,
//                               ),
//                               elevation: 4,
//                             ),
//                           ),
//                         ),
//                         const SizedBox(height: 12),
//                         // Message Family — now opens in-app chat
//                         SizedBox(
//                           width: double.infinity,
//                           height: 56,
//                           child: ElevatedButton.icon(
//                             onPressed: () {
//                               showModalBottomSheet(
//                                 context: context,
//                                 isScrollControlled: true,
//                                 useSafeArea: true,
//
//                                 backgroundColor: Colors.transparent,
//                                 builder: (_) => const FamilyChatScreen(),
//                               );
//                             },
//                             icon: const Icon(
//                               Icons.chat_bubble_outline,
//                               size: 24,
//                             ),
//                             label: const Text(
//                               'Message Family',
//                               style: TextStyle(
//                                 fontSize: 17,
//                                 fontWeight: FontWeight.bold,
//                               ),
//                             ),
//                             style: ElevatedButton.styleFrom(
//                               backgroundColor: Colors.white,
//                               foregroundColor: ShieldColors.textBody,
//                               shape: RoundedRectangleBorder(
//                                 borderRadius: ShieldDesign.roundedTwelve,
//                               ),
//                               elevation: 2,
//                             ),
//                           ),
//                         ),
//                         const SizedBox(height: 32),
//
//                         // Family Status — BUG FIX: show name instead of role
//                         Text(
//                           'FAMILY STATUS',
//                           style: Theme.of(context).textTheme.labelMedium
//                               ?.copyWith(
//                             fontWeight: FontWeight.bold,
//                             letterSpacing: 1.2,
//                           ),
//                         ),
//                         const SizedBox(height: 16),
//                         StreamBuilder<List<Map<String, dynamic>>>(
//                           stream: _membersController?.stream,
//                           builder: (context, memberSnapshot) {
//                             if (memberSnapshot.connectionState ==
//                                 ConnectionState.waiting) {
//                               return const Center(
//                                 child: CircularProgressIndicator(),
//                               );
//                             }
//                             final members = memberSnapshot.data ?? [];
//                             final parents = members
//                                 .where(
//                                   (m) =>
//                               m['role'] == 'leader' ||
//                                   m['role'] == 'monitor',
//                             )
//                                 .toList();
//
//                             if (parents.isEmpty) {
//                               return const Text('No parents online.');
//                             }
//
//                             return Column(
//                               children: parents
//                                   .map(
//                                     (member) => Padding(
//                                   padding: const EdgeInsets.only(
//                                     bottom: 12,
//                                   ),
//                                   child: ParentLocationRow(
//                                     // FIX: Display name, not role
//                                     name:
//                                     member['full_name'] ??
//                                         'Family Member',
//                                     location: 'Active on Shield',
//                                     // Assuming 'memberLoc' was intended to be this static string or derived elsewhere
//                                     isOnline: true,
//                                     // Assuming 'isOnline' was intended to be this static boolean or derived elsewhere
//                                     avatarUrl:
//                                     member['avatar_url'] as String?,
//                                   ),
//                                 ),
//                               )
//                                   .toList(),
//                             );
//                           },
//                         ),
//                         const SizedBox(height: 100),
//                       ],
//                     ),
//                   ),
//                 ),
//               ],
//             );
//           },
//           loading: () => const Center(child: CircularProgressIndicator()),
//           error: (e, st) => Center(child: Text('Error: $e')),
//         ),
//       ),
//       // Elder-portal style anchored bottom bar
//       bottomNavigationBar: Container(
//         color: Colors.white,
//         child: SafeArea(
//           top: false,
//           child: Padding(
//             padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
//             child: Row(
//               children: [
//                 // Large EMERGENCY button
//                 Expanded(
//                   flex: 3,
//                   child: AnimatedContainer(
//                     duration: const Duration(milliseconds: 300),
//                     height: 60,
//                     child: ElevatedButton(
//                       onPressed: _startSosCountdown,
//                       style: ElevatedButton.styleFrom(
//                         backgroundColor: _sosCountdownActive
//                             ? Colors.orange
//                             : ShieldColors.urgentRed,
//                         foregroundColor: Colors.white,
//                         shape: RoundedRectangleBorder(
//                           borderRadius: ShieldDesign.roundedTwelve,
//                         ),
//                         elevation: 6,
//                       ),
//                       child: Row(
//                         mainAxisAlignment: MainAxisAlignment.center,
//                         children: [
//                           const Icon(Icons.warning_rounded, size: 24),
//                           const SizedBox(width: 8),
//                           Flexible(
//                             child: Text(
//                               _sosCountdownActive
//                                   ? 'CANCEL ($_sosCountdown)'
//                                   : 'EMERGENCY',
//                               style: const TextStyle(
//                                 fontWeight: FontWeight.bold,
//                                 fontSize: 15,
//                                 letterSpacing: 1,
//                               ),
//                               overflow: TextOverflow.ellipsis,
//                             ),
//                           ),
//                         ],
//                       ),
//                     ),
//                   ),
//                 ),
//                 const SizedBox(width: 8),
//                 // MENU button (command center)
//                 Expanded(
//                   flex: 3,
//                   child: SizedBox(
//                     height: 60,
//                     child: ElevatedButton(
//                       onPressed: () {
//                         print("dss");
//                         showModalBottomSheet(
//                           context: context,
//                           isScrollControlled: true,
//                           backgroundColor: Colors.transparent,
//                           builder: (_) => const CommandCenterSheet(),
//                         );
//                       },
//                       style: ElevatedButton.styleFrom(
//                         backgroundColor: ShieldColors.activeTeal,
//                         foregroundColor: Colors.white,
//                         shape: RoundedRectangleBorder(
//                           borderRadius: ShieldDesign.roundedTwelve,
//                         ),
//                         elevation: 4,
//                       ),
//                       child: const Row(
//                         mainAxisAlignment: MainAxisAlignment.center,
//                         children: [
//                           Icon(Icons.grid_view_rounded, size: 20),
//                           SizedBox(width: 2),
//                           Text(
//                             'MENU',
//                             style: TextStyle(
//                               fontWeight: FontWeight.bold,
//                               fontSize: 14,
//                             ),
//                           ),
//                         ],
//                       ),
//                     ),
//                   ),
//                 ),
//               ],
//             ),
//           ),
//         ),
//       ),
//     );
//   }
// }
//
// class ParentLocationRow extends StatelessWidget {
//   final String name;
//   final String location;
//   final bool isOnline;
//   final String? avatarUrl;
//
//   const ParentLocationRow({
//     super.key,
//     required this.name,
//     required this.location,
//     required this.isOnline,
//     this.avatarUrl,
//   });
//
//   @override
//   Widget build(BuildContext context) {
//     return Row(
//       children: [
//         CircleAvatar(
//           radius: 24,
//           backgroundColor: Colors.grey.shade200,
//           backgroundImage: avatarUrl != null ? NetworkImage(avatarUrl!) : null,
//           child: avatarUrl == null
//               ? Icon(Icons.person, color: Colors.grey.shade400)
//               : null,
//         ),
//         const SizedBox(width: 16),
//         Expanded(
//           child: Column(
//             crossAxisAlignment: CrossAxisAlignment.start,
//             children: [
//               Text(
//                 name,
//                 style: Theme.of(context).textTheme.titleMedium?.copyWith(
//                   fontWeight: FontWeight.bold,
//                   color: ShieldColors.textBody,
//                 ),
//               ),
//               Row(
//                 children: [
//                   Icon(
//                     Icons.location_on_outlined,
//                     size: 14,
//                     color: Colors.grey.shade500,
//                   ),
//                   const SizedBox(width: 4),
//                   Text(
//                     location,
//                     style: Theme.of(context).textTheme.bodySmall?.copyWith(
//                       color: Colors.grey.shade600,
//                     ),
//                   ),
//                 ],
//               ),
//             ],
//           ),
//         ),
//         Container(
//           width: 12,
//           height: 12,
//           decoration: BoxDecoration(
//             color: isOnline ? const Color(0xFF00E676) : Colors.grey,
//             shape: BoxShape.circle,
//           ),
//         ),
//       ],
//     );
//   }
// }
