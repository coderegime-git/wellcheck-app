import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:go_router/go_router.dart';
import 'package:health/health.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:purchases_ui_flutter/purchases_ui_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:well_check_v3/config/constants.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';
import 'package:well_check_v3/features/profile/referral_detail.dart';
import 'package:well_check_v3/features/profile/sales_person_qr_code.dart';
import 'package:well_check_v3/services/referral_service.dart';

import '../../core/data/health_repository.dart';
import '../../core/data/subscription_provider.dart';
import '../../core/navigation/shield_router.dart';
import '../../core/notifications/medication_notification_service.dart';
import '../../core/notifications/push_notification_service.dart';
import '../../main.dart';
import '../safety/services/purchase_services.dart';
import 'health_kit_screen.dart';

class ProfileSettingsView extends ConsumerStatefulWidget {
  const ProfileSettingsView({super.key});

  @override
  ConsumerState<ProfileSettingsView> createState() =>
      _ProfileSettingsViewState();
}

class _ProfileSettingsViewState extends ConsumerState<ProfileSettingsView> {
  bool _isUploading = false;
  bool isLoad = false;
  bool _isLoggingOut = false;
  String? _avatarUrl;

  @override
  void initState() {
    super.initState();
    _loadAvatar();
  }

  Future<void> _openRatingPage() async {
    final uri = Uri.parse(
      Platform.isIOS
          ? 'https://apps.apple.com/app/id6764582880?action=write-review'
          : 'https://play.google.com/store/apps/details?id=com.anwiik.well_check_v3',
    );
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('Could not open rating page: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open the app store page.')),
        );
      }
    }
  }

  Future<void> _loadAvatar() async {
    try {
      final userId = Supabase.instance.client.auth.currentUser?.id;
      if (userId == null) return;
      final result = await Supabase.instance.client
          .from('profiles')
          .select('avatar_url')
          .eq('id', userId)
          .maybeSingle();
      if (result != null && result['avatar_url'] != null && mounted) {
        setState(() => _avatarUrl = result['avatar_url'] as String);
      }
    } catch (_) {}
  }

  Future<void> _pickAndUploadAvatar() async {
    final picker = ImagePicker();
    final XFile? image = await picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 512,
      maxHeight: 512,
      imageQuality: 80,
    );
    if (image == null) return;

    setState(() => _isUploading = true);
    try {
      final userId = Supabase.instance.client.auth.currentUser?.id;
      if (userId == null) throw Exception('Not logged in');

      final bytes = await image.readAsBytes();
      final ext = image.path.split('.').last;
      final filePath = '$userId/avatar.$ext';

      // Upload to Supabase Storage
      await Supabase.instance.client.storage
          .from('avatars')
          .uploadBinary(
            filePath,
            bytes,
            fileOptions: const FileOptions(upsert: true),
          );

      // Get public URL
      final publicUrl = Supabase.instance.client.storage
          .from('avatars')
          .getPublicUrl(filePath);

      // Update profile
      await Supabase.instance.client
          .from('profiles')
          .update({'avatar_url': publicUrl})
          .eq('id', userId);
      final result = await Supabase.instance.client
          .from('profiles')
          .update({'avatar_url': publicUrl})
          .eq('id', userId)
          .select();

      print(result);
      if (mounted) {
        setState(() => _avatarUrl = publicUrl);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Profile photo updated!'),
            backgroundColor: ShieldColors.safeZoneGreen,
          ),
        );
      }
    } catch (e) {
      print(e.toString());
      print("Storagee");
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Upload failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      final profileAsync = ref.watch(currentUserProfileProvider);
      //ref.invalidate(currentUserProfileProvider);

      if (profileAsync.value!.role != "senior") {
        ref.invalidate(currentUserProfileProvider);

        ref.invalidate(userRoleProvider);
      }
      if (mounted) setState(() => _isUploading = false);
    }
  }

  final sharedSecureStorage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock,
      // ✅ This ensures token persists after logout and is accessible on first unlock
    ),
  );

  Future<void> _logoutData() async {
    try {
      // ✅ STEP 1 — Refresh session first to get valid access token
      Session? session;
      try {
        final refreshed = await Supabase.instance.client.auth.refreshSession();
        session = refreshed.session;
        debugPrint('REFRESHED SESSION: ${session?.refreshToken}');
      } catch (e) {
        // Use current session if refresh fails
        session = Supabase.instance.client.auth.currentSession;
        debugPrint('USING CURRENT SESSION: ${session?.refreshToken}');
      }

      final accessToken = session?.accessToken;
      debugPrint('ACCESS TOKEN FOR LOGOUT: $accessToken');

      // ✅ STEP 2 — Save tokens before logout
      if (session != null) {
        await sharedSecureStorage.write(
          key: 'supabase_refresh_token',
          value: session.refreshToken ?? '',
        );
        await sharedSecureStorage.write(
          key: 'supabase_access_token',
          value: session.accessToken,
        );
        await sharedSecureStorage.write(
          key: 'biometric_login_enabled',
          value: 'true',
        );
        debugPrint('LOGOUT — token saved: ${session.refreshToken}');
      }

      // ✅ STEP 3 — Stop services
      await PushNotificationService.saveTokenToProfile(null);
      final prefs = await SharedPreferences.getInstance();
      //  await prefs.setBool('priv_biometric', false);
      FlutterBackgroundService().invoke('stopService');

      await dotenv.load(fileName: ".env");

      final supabaseUrl = dotenv.env['SUPABASE_URL'] ?? '';
      final supabaseKey = dotenv.env['SUPABASE_ANON_KEY'] ?? '';
      final res = await http.post(
        Uri.parse('$supabaseUrl/auth/v1/logout?scope=local'),
        headers: {
          'Content-Type': 'application/json',
          'apikey': supabaseKey,
          'Authorization': 'Bearer $accessToken',
        },
      );
      debugPrint('LOGOUT RESPONSE: ${res.statusCode} ${res.body}');

      // ✅ STEP 5 — Clear local state and navigate
      if (res.statusCode == 204) {
        await Supabase.instance.client.auth.signOut(scope: SignOutScope.local);
      } else {
        // Fallback — just navigate manually
        final router = ref.read(shieldRouterProvider);
        router.go('/');
      }

      // ✅ STEP 6 — RC logout
      try {
        await PurchasesService.instance.logOut();
      } catch (e) {
        debugPrint('[RC] logOut skipped: $e');
      }
    } catch (e) {
      debugPrint('Logout error: $e');
      // Always navigate to login even on error
      final router = ref.read(shieldRouterProvider);
      router.go('/');
    }
  }

  // Future<void> _logout() async {
  //   final confirmed = await showDialog<bool>(
  //     context: context,
  //     builder: (ctx) => AlertDialog(
  //       title: const Text('Log Out?'),
  //       content: const Text('You will be signed out of the Shield network.'),
  //       actions: [
  //         TextButton(
  //           onPressed: () => Navigator.pop(ctx, false),
  //           child: const Text('Cancel'),
  //         ),
  //         ElevatedButton(
  //           style: ElevatedButton.styleFrom(
  //             backgroundColor: ShieldColors.urgentRed,
  //           ),
  //           onPressed: () => Navigator.pop(ctx, true),
  //           child: const Text('Log Out', style: TextStyle(color: Colors.white)),
  //         ),
  //       ],
  //     ),
  //   );
  //   if (confirmed != true) return;
  //
  //   setState(() => _isLoggingOut = true);
  //
  //   _logoutData();
  // }
  Future<void> _showLogoutConfirmation() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text(
          'Log Out',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        content: const Text('Are you sure you want to log out?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(
              'Cancel',
              style: TextStyle(color: Colors.grey.shade800),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              'Log Out',
              style: TextStyle(
                color: ShieldColors.urgentRed,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await _logout();
    }
  }

  Future<void> _logout() async {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    await ReferralService.instance.clearReferralCode();
    MedicationNotificationService.cancelScheduledReminders();

    setState(() {
      _isLoggingOut = true;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('priv_biometric', false);
    //await prefs.setBool('is_logged_in', false);
    await prefs.setString('last_user_profile', "");
    await PushNotificationService.saveTokenToProfile(null);
    FlutterBackgroundService().invoke('stopService');

    //  await prefs.setBool('priv_biometric', false);
    try {
      await PurchasesService.instance.logOut();
      await stopWellCheckService();
    } catch (e) {
      debugPrint('[RC] logOut skipped: $e');
    }
    await Supabase.instance.client.auth.signOut();
    ref.read(shieldRouterProvider).go('/');
  }

  Future<CustomerInfo> waitForEntitlementUpdate(
    String expectedProductId, {
    int retries = 5,
  }) async {
    for (var i = 0; i < retries; i++) {
      await Purchases.invalidateCustomerInfoCache();
      final info = await Purchases.getCustomerInfo();
      final active = info.entitlements.active.values;
      if (active.any((e) => e.productIdentifier == expectedProductId)) {
        return info;
      }
      await Future.delayed(const Duration(seconds: 2));
    }
    return Purchases.getCustomerInfo();
  }

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(currentUserProfileProvider);

    return Container(
      decoration: const BoxDecoration(
        color: ShieldColors.backgroundWhite,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 24),
              decoration: BoxDecoration(
                color: Colors.grey.shade300,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Text(
              'Profile & Settings',
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 24),

            // Avatar
            GestureDetector(
              onTap: _isUploading ? null : _pickAndUploadAvatar,
              child: Stack(
                alignment: Alignment.bottomRight,
                children: [
                  CircleAvatar(
                    radius: 48,
                    backgroundColor: ShieldColors.activeTeal.withValues(
                      alpha: 0.1,
                    ),
                    backgroundImage: _avatarUrl != null
                        ? CachedNetworkImageProvider(
                            '$_avatarUrl?t=${DateTime.now().millisecondsSinceEpoch}',
                          )
                        : null,
                    child: _isUploading
                        ? const CircularProgressIndicator()
                        : _avatarUrl == null
                        ? const Icon(
                            Icons.person,
                            size: 48,
                            color: ShieldColors.activeTeal,
                          )
                        : null,
                  ),
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: const BoxDecoration(
                      color: ShieldColors.activeTeal,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.camera_alt,
                      size: 16,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),

            // Name & Role
            profileAsync.when(
              data: (profile) {
                if (profile == null) return const SizedBox.shrink();
                return Column(
                  children: [
                    Text(
                      profile.fullName ?? 'User',
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: ShieldColors.activeTeal.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        profile.role.toUpperCase(),
                        style: const TextStyle(
                          color: ShieldColors.activeTeal,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 1.5,
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      Supabase.instance.client.auth.currentUser?.email ??
                          Supabase.instance.client.auth.currentUser?.phone ??
                          '',
                      style: TextStyle(
                        color: Colors.grey.shade600,
                        fontSize: 13,
                      ),
                    ),
                  ],
                );
              },
              loading: () => const CircularProgressIndicator(),
              error: (e, st) => Text('Error: $e'),
            ),

            const SizedBox(height: 16),
            const Divider(),
            const SizedBox(height: 16),

            // Settings items
            _settingsItem(
              icon: Icons.camera_alt,
              label: 'Change Profile Photo',
              onTap: _pickAndUploadAvatar,
            ),
            _settingsItem(
              icon: Icons.notifications_outlined,
              label: 'Notification Preferences',
              onTap: () {
                Navigator.of(context).pop();
                showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  builder: (_) => const _NotificationPrefsSheet(),
                );
              },
            ),
            _settingsItem(
              icon: Icons.star_outline_rounded,
              label: 'Rate Well-Check',
              onTap: _openRatingPage,
            ),
            // _settingsItem(
            //   icon: Icons.description,
            //   label: 'Referral Details',
            //   onTap: () {
            //     showModalBottomSheet(
            //       context: context,
            //       useSafeArea: true,
            //       isScrollControlled: true,
            //       backgroundColor: Colors.transparent,
            //       builder: (_) => const ReferralDetailsScreen(),
            //     );
            //   },
            // ),
            // _settingsItem(
            //   icon: Icons.mobile_screen_share_sharp,
            //   label: 'Refer a friend',
            //   onTap: () async {
            //     final ref = profileAsync.value?.referralCode;
            //
            //     if (ref == null || ref.isEmpty) {
            //       ScaffoldMessenger.of(context).showSnackBar(
            //         const SnackBar(
            //           content: Text('Referral code not available'),
            //         ),
            //       );
            //       return;
            //     }
            //     final referralUrl = 'https://well-check.com/ref/$ref';
            //     showModalBottomSheet(
            //       context: context,
            //       useSafeArea: true,
            //       isScrollControlled: true,
            //       backgroundColor: Colors.transparent,
            //       builder: (_) => SalespersonQrScreen(referralUrl: referralUrl),
            //     );
            //   },
            // ),
            _settingsItem(
              icon: Icons.shield_outlined,
              label: 'Privacy & Security',
              onTap: () {
                Navigator.of(context).pop();
                showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  builder: (_) => const _PrivacySecuritySheet(),
                );
              },
            ),
            // In your settings screen (ProfileSettingsView or wherever settings lives)
            Consumer(
              builder: (context, ref, _) {
                final sub = ref.watch(subscriptionProvider);
                return sub.when(
                  loading: () => const SizedBox.shrink(),
                  error: (_, __) => const SizedBox.shrink(),
                  data: (state) {
                    if (!state.isWellCheckPro) return const SizedBox.shrink();
                    return ListTile(
                      leading: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE1F5EE),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.workspace_premium,
                          color: Color(0xFF007F80),
                          size: 20,
                        ),
                      ),
                      title: const Text('Manage Subscription'),
                      subtitle: const Text('Cancel, restore or get help'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () async {
                        await Purchases.invalidateCustomerInfoCache();
                        await Purchases.getCustomerInfo();

                        await RevenueCatUI.presentCustomerCenter(
                          onManagementOptionSelected:
                              (productId, action) async {
                                await Purchases.invalidateCustomerInfoCache();
                                final customerInfo =
                                    await Purchases.getCustomerInfo();
                                print(customerInfo.entitlements.active);
                              },
                        );

                        await Purchases.invalidateCustomerInfoCache();
                        final customerInfo = await Purchases.getCustomerInfo();
                        print(customerInfo.entitlements.active);
                      },
                    );
                  },
                );
              },
            ),

            // const Spacer(),
            Text(
              "Version: ${Platform.isAndroid ? Constants.androidAppVersion : Constants.iOSAppVersion}",
            ),
            SizedBox(height: 10),
            GestureDetector(
              child: Container(
                padding: EdgeInsets.all(10),
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.red),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: isLoad
                    ? Center(
                        child: SizedBox(
                          height: 25,
                          width: 25,
                          child: CircularProgressIndicator(color: Colors.red),
                        ),
                      )
                    : Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.delete_forever, color: Colors.red),
                          SizedBox(width: 10),
                          const Text(
                            'Delete Account',
                            style: TextStyle(color: Colors.red),
                          ),
                        ],
                      ),
              ),
              onTap: () async {
                if (isLoad) return;
                final confirm = await showDialog<bool>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: const Text('Delete Account'),
                    content: const Text(
                      'Are you sure? This action cannot be undone.',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('Cancel'),
                      ),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.red,
                        ),
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('Delete'),
                      ),
                    ],
                  ),
                );

                if (confirm == true) {
                  await deleteAccount();
                }
              },
            ),
            SizedBox(height: 10),

            // Log Out Button
            SizedBox(
              width: double.infinity,
              height: 52,
              child: ElevatedButton.icon(
                onPressed: _isLoggingOut ? null : _showLogoutConfirmation,
                style: ElevatedButton.styleFrom(
                  backgroundColor: ShieldColors.urgentRed,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: ShieldDesign.roundedTwelve,
                  ),
                ),
                icon: _isLoggingOut
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          color: Colors.white,
                          strokeWidth: 2,
                        ),
                      )
                    : const Icon(Icons.logout),
                label: Text(_isLoggingOut ? 'Logging out...' : 'Log Out'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> deleteAccount() async {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    await ReferralService.instance.clearReferralCode();
    MedicationNotificationService.cancelScheduledReminders();

    try {
      final user = Supabase.instance.client.auth.currentUser;

      if (user == null) return;
      setState(() {
        isLoad = true;
      });
      await Future.delayed(Duration(seconds: 2));
      await Supabase.instance.client
          .from('profiles')
          .delete()
          .eq('id', user.id);

      // Delete auth user via Edge Function
      final response = await Supabase.instance.client.functions.invoke(
        'delete-user',
        body: {'user_id': user.id},
      );

      if (response.status == 200) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("Account deleted successfully")));
      } else {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("Failed to delete account")));
      }
      try {
        await Supabase.instance.client.auth.signOut(scope: SignOutScope.local);
      } catch (e) {
        debugPrint('[Auth] local signOut skipped: $e');
      }
      // ✅ Wipe ALL biometric/session data — regardless of success/failure of edge function
      await sharedSecureStorage.delete(key: 'supabase_access_token');
      await sharedSecureStorage.delete(key: 'supabase_refresh_token');
      await sharedSecureStorage.delete(key: 'biometric_login_enabled');
      await sharedSecureStorage.delete(key: 'saved_email');
      await sharedSecureStorage.delete(key: 'saved_password');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('priv_biometric', false);
      // await prefs.setBool('is_logged_in', false);
      await prefs.setBool('has_seen_leader_onboarding', false);
      await prefs.setString('last_user_profile', "");

      // RC cleanup
      try {
        await PurchasesService.instance.logOut();
        await stopWellCheckService();
      } catch (e) {
        debugPrint('[RC] logOut skipped: $e');
      }

      setState(() {
        isLoad = false;
      });

      if (mounted) ref.read(shieldRouterProvider).go('/');
      //
      ///
      debugPrint('Account deleted');
    } catch (e) {
      setState(() {
        isLoad = false;
      });
      debugPrint('Delete account error: $e');
    }
  }

  Widget _settingsItem({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: ShieldColors.activeTeal.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(icon, color: ShieldColors.activeTeal, size: 20),
      ),
      title: Text(label, style: const TextStyle(fontWeight: FontWeight.w500)),
      trailing: const Icon(Icons.chevron_right, color: Colors.grey),
      onTap: onTap,
    );
  }
}

class _NotificationPrefsSheet extends StatefulWidget {
  const _NotificationPrefsSheet();

  @override
  State<_NotificationPrefsSheet> createState() =>
      _NotificationPrefsSheetState();
}

class _NotificationPrefsSheetState extends State<_NotificationPrefsSheet> {
  bool _sosAlerts = true;
  bool _checkInAlerts = true;
  bool _medicationReminders = true;
  bool _calendarReminders = true;
  bool _safeZoneAlerts = true;
  bool _drivingAlerts = false;
  bool heartBeat = true;
  final Health _health = Health();
  final List<HealthDataType> _healthTypes = [
    HealthDataType.HEART_RATE,
    HealthDataType.STEPS,
    HealthDataType.SLEEP_ASLEEP,
    HealthDataType.BLOOD_OXYGEN,
    HealthDataType.HEART_RATE_VARIABILITY_SDNN,
    HealthDataType.ELECTRODERMAL_ACTIVITY,
  ];

  @override
  void initState() {
    super.initState();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _sosAlerts = prefs.getBool('notif_sos') ?? true;
      _checkInAlerts = prefs.getBool('notif_checkin') ?? true;
      _medicationReminders = prefs.getBool('notif_med') ?? true;
      _calendarReminders = prefs.getBool('notif_cal') ?? true;
      _safeZoneAlerts = prefs.getBool('notif_safezone') ?? true;
      _drivingAlerts = prefs.getBool('notif_driving') ?? false;
      heartBeat = prefs.getBool('priv_heartbeat') ?? true;
    });
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('notif_sos', _sosAlerts);
    await prefs.setBool('notif_checkin', _checkInAlerts);
    await prefs.setBool('notif_med', _medicationReminders);
    await prefs.setBool('notif_cal', _calendarReminders);
    await prefs.setBool('notif_safezone', _safeZoneAlerts);
    await prefs.setBool('notif_driving', _drivingAlerts);
    await prefs.setBool('priv_heartbeat', heartBeat);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: ShieldColors.backgroundWhite,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.only(bottom: 24),
            decoration: BoxDecoration(
              color: Colors.grey.shade300,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Text(
            'Notification Preferences',
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 24),
          // SwitchListTile(
          //   title: const Text('Emergency SOS Alerts'),
          //   subtitle: const Text('Always recommended'),
          //   value: _sosAlerts,
          //   activeColor: ShieldColors.urgentRed,
          //   onChanged: (v) => setState(() => _sosAlerts = v),
          // ),
          if (!Platform.isAndroid)
            SwitchListTile(
              title: const Text('Sync Heart Rate'),
              //    subtitle: const Text('AES-256 encryption for all vault files'),
              value: heartBeat,
              activeColor: ShieldColors.activeTeal,
              onChanged: (value) async {
                if (value) {
                  final healthRepo = HealthRepository(Supabase.instance.client);
                  print("aaaaa");
                  try {
                    final granted = await healthRepo.requestPermissions();
                    print("bbbbb");
                    print(granted);
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.setBool('priv_heartbeat', granted);
                    setState(() => heartBeat = granted);
                    print("ccccc");
                  } catch (e) {
                    final prefs = await SharedPreferences.getInstance();
                    print("dddddd");

                    await prefs.setBool('priv_heartbeat', false);

                    debugPrint(
                      '[ProfileSetup] HealthKit permission request failed: $e',
                    );
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          'HealthKit permission request failed: $e',
                        ),
                      ),
                    );
                    setState(() => heartBeat = false);
                  }
                } else {
                  print("sasasa");
                  setState(() => heartBeat = false);
                }
                print("eeeeee");

                //final prefs = await SharedPreferences.getInstance();

                // prefs.getBool('priv_heartbeat') ?? true;
              },
            ),
          SwitchListTile(
            title: const Text('Check-In Notifications'),
            value: _checkInAlerts,
            activeColor: ShieldColors.activeTeal,
            onChanged: (v) => setState(() => _checkInAlerts = v),
          ),
          SwitchListTile(
            title: const Text('Medication Reminders'),
            value: _medicationReminders,
            activeColor: ShieldColors.activeTeal,
            onChanged: (v) => setState(() => _medicationReminders = v),
          ),
          // SwitchListTile(
          //   title: const Text('Calendar Reminders'),
          //   value: _calendarReminders,
          //   activeColor: ShieldColors.activeTeal,
          //   onChanged: (v) => setState(() => _calendarReminders = v),
          // ),
          //
          // SwitchListTile(
          //   title: const Text('Safe Zone Entry/Exit'),
          //   value: _safeZoneAlerts,
          //   activeColor: ShieldColors.activeTeal,
          //   onChanged: (v) => setState(() => _safeZoneAlerts = v),
          // ),
          SwitchListTile(
            title: const Text('Driving Alerts'),
            value: _drivingAlerts,
            activeColor: Colors.orange,
            onChanged: (v) => setState(() => _drivingAlerts = v),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: () async {
                await _savePrefs();
                if (mounted) {
                  Navigator.pop(context);
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Preferences saved!'),
                      backgroundColor: ShieldColors.safeZoneGreen,
                    ),
                  );
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: ShieldColors.activeTeal,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: ShieldDesign.roundedTwelve,
                ),
              ),
              child: const Text('Save Preferences'),
            ),
          ),
        ],
      ),
    );
  }
}

class _PrivacySecuritySheet extends StatefulWidget {
  const _PrivacySecuritySheet();

  @override
  State<_PrivacySecuritySheet> createState() => _PrivacySecuritySheetState();
}

class _PrivacySecuritySheetState extends State<_PrivacySecuritySheet> {
  bool _locationSharing = true;
  bool _biometricLock = false;
  bool _encryptedVault = true;

  @override
  void initState() {
    super.initState();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _locationSharing = prefs.getBool('priv_location') ?? true;
      _biometricLock = prefs.getBool('priv_biometric') ?? false;
      _encryptedVault = prefs.getBool('priv_vault') ?? true;
    });
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('priv_location', _locationSharing);
    await prefs.setBool('priv_biometric', _biometricLock);
    await prefs.setBool('priv_vault', _encryptedVault);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: ShieldColors.backgroundWhite,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.only(bottom: 24),
            decoration: BoxDecoration(
              color: Colors.grey.shade300,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Text(
            'Privacy & Security',
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 24),
          // SwitchListTile(
          //   title: const Text('Share Location with Family'),
          //   subtitle: const Text('Required for safe zone tracking'),
          //   value: _locationSharing,
          //   activeColor: ShieldColors.activeTeal,
          //   onChanged: (v) => setState(() => _locationSharing = v),
          // ),
          SwitchListTile(
            title: const Text('Biometric Lock (Face ID / Touch ID)'),
            subtitle: const Text('Require authentication to open app'),
            value: _biometricLock,
            activeColor: ShieldColors.activeTeal,
            onChanged: (v) => setState(() => _biometricLock = v),
          ),
          SwitchListTile(
            title: const Text('End-to-End Encrypted Vault'),
            subtitle: const Text('AES-256 encryption for all vault files'),
            value: _encryptedVault,
            activeColor: ShieldColors.activeTeal,
            onChanged: (v) => setState(() => _encryptedVault = v),
          ),
          ListTile(
            //    leading: const Icon(Icons.favorite),
            title: const Text('Health Monitoring'),
            subtitle: const Text('Manage Apple Health integration'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const HealthKitInfoScreen()),
              );
            },
          ),
          const SizedBox(height: 16),

          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: ShieldColors.activeTeal.withValues(alpha: 0.05),
              borderRadius: ShieldDesign.roundedTwelve,
              border: Border.all(
                color: ShieldColors.activeTeal.withValues(alpha: 0.2),
              ),
            ),
            child: const Row(
              children: [
                Icon(Icons.lock, color: ShieldColors.activeTeal, size: 20),
                SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Your data is encrypted in transit and at rest. Only your family members can see your location.',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: () async {
                await _savePrefs();
                if (mounted) {
                  Navigator.pop(context);
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Security settings saved!'),
                      backgroundColor: ShieldColors.safeZoneGreen,
                    ),
                  );
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: ShieldColors.activeTeal,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: ShieldDesign.roundedTwelve,
                ),
              ),
              child: const Text('Save Settings'),
            ),
          ),
        ],
      ),
    );
  }
}
