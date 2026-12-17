import 'dart:async';
import 'dart:convert';
import 'package:country_code_picker/country_code_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/core/data/auth_repository.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';
import 'package:well_check_v3/core/navigation/shield_router.dart';
import 'package:well_check_v3/features/auth/registration_screen.dart';

import '../safety/services/pulse_service.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _isLoading = false;
  bool _isBiometricAvailable = false;
  bool _obscurePassword = true;

  // Toggle between OTP and Password login
  bool _usePasswordLogin = false;
  final _formKey = GlobalKey<FormState>();

  final _localAuth = LocalAuthentication();
  final sharedSecureStorage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock,
      // ✅ This ensures token persists after logout and is accessible on first unlock
    ),
  );
  bool _biometricLoginAvailable = false;
  final _phoneController = TextEditingController();
  OtpMethod _method = OtpMethod.email;
  String _dialCode = '+1';

  String get _fullPhone =>
      '$_dialCode${_phoneController.text.replaceAll(RegExp(r'\D'), '').replaceFirst(RegExp(r'^0+'), '')}';

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    _phoneController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _checkBiometricLoginAvailable();
  }

  Future<void> _checkBiometricLoginAvailable() async {
    // ✅ Check if user has logged in before
    final enabled = await sharedSecureStorage.read(
      key: 'biometric_login_enabled',
    );
    if (enabled != 'true') {
      debugPrint(
        'Biometric login not enabled — first install or never logged in',
      );
      return; // ✅ Don't show biometric button
    }

    final canCheck = await _localAuth.canCheckBiometrics;
    final isSupported = await _localAuth.isDeviceSupported();

    if (mounted) {
      setState(() => _biometricLoginAvailable = canCheck && isSupported);
    }
  }

  // Future<void> _loginWithBiometrics() async {
  //   try {
  //     final authenticated = await _localAuth.authenticate(
  //       localizedReason: 'Sign in to Well-Check',
  //       options: const AuthenticationOptions(
  //         stickyAuth: true,
  //         biometricOnly: false,
  //       ),
  //     );
  //
  //     if (!authenticated) return;
  //
  //     // ✅ Check if SharedPreferences is fresh (reinstall)
  //     final prefs = await SharedPreferences.getInstance();
  //     final wasLoggedIn = prefs.getBool('is_logged_in') ?? false;
  //
  //     // SharedPreferences clears on reinstall but Keychain doesn't
  //     // If is_logged_in was never set, this is a reinstall
  //     final biometricEnabled = await sharedSecureStorage.read(
  //       key: 'biometric_login_enabled',
  //     );
  //
  //     if (biometricEnabled == 'true' && !wasLoggedIn) {
  //       // Could be reinstall — check if Supabase session exists
  //       final session = Supabase.instance.client.auth.currentSession;
  //       if (session == null) {
  //         // Reinstall detected — clear keychain and ask to login
  //         await sharedSecureStorage.delete(key: 'biometric_login_enabled');
  //         await sharedSecureStorage.delete(key: 'supabase_refresh_token');
  //         await sharedSecureStorage.delete(key: 'supabase_access_token');
  //         setState(() => _biometricLoginAvailable = false);
  //
  //         if (mounted) {
  //           ScaffoldMessenger.of(context).showSnackBar(
  //             const SnackBar(
  //               content: Text('Please sign in again after reinstall.'),
  //             ),
  //           );
  //         }
  //         return;
  //       }
  //     }
  //
  //     await prefs.setBool('is_logged_in', true);
  //     if (mounted) context.go('/dashboard');
  //   } catch (e) {
  //     debugPrint('Biometric error: $e');
  //   }
  // }

  Future<bool> _loginWithBiometrics() async {
    try {
      final authenticated = await _localAuth.authenticate(
        localizedReason: 'Authenticate to sign in to Well-Check',
        // biometricOnly: true,
        options: const AuthenticationOptions(
          stickyAuth: true,
          biometricOnly: false,
        ),
      );

      if (!authenticated) return false;

      final email = await sharedSecureStorage.read(key: 'biometric_email');

      final password = await sharedSecureStorage.read(
        key: 'biometric_password',
      );

      if (email == null || password == null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("Session expired please login")));

        return false;
      }

      final response = await Supabase.instance.client.auth.signInWithPassword(
        email: email,
        password: password,
      );

      if (response.user == null) {
        print("ddadadad");
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("Session expired please login")));

        return false;
      }

      // final prefs = await SharedPreferences.getInstance();
      // await prefs.setBool('is_logged_in', true);
      await ref.read(authRepositoryProvider).syncEmailToProfile();

      return true;
    } catch (e) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text("Session expired please login")));
      debugPrint('Biometric login error: $e');
      return false;
    }
  }

  void _showTokenExpiredError() async {
    // Clear stale tokens
    await sharedSecureStorage.delete(key: 'biometric_login_enabled');
    await sharedSecureStorage.delete(key: 'supabase_access_token');
    await sharedSecureStorage.delete(key: 'supabase_refresh_token');

    setState(() {
      _biometricLoginAvailable = false;
      _isLoading = false;
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Session expired. Please sign in again.'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // OTP / Magic link login
  // Future<void> _handleOtpLogin() async {
  //   if (_emailController.text.trim().isEmpty) {
  //     ScaffoldMessenger.of(
  //       context,
  //     ).showSnackBar(const SnackBar(content: Text('Please enter your email.')));
  //     return;
  //   }
  //   setState(() => _isLoading = true);
  //   try {
  //     if (_formKey.currentState!.validate()) {
  //       if (_emailController.text != "reviewer@wellcheck.com" &&
  //           _emailController.text != "admin@wellcheck.com") {
  //         final authRepo = ref.read(authRepositoryProvider);
  //         await authRepo.signInWithMagicLink(_emailController.text.trim(), '');
  //         if (mounted) {
  //           ScaffoldMessenger.of(context).showSnackBar(
  //             const SnackBar(
  //               content: Text('Verification PIN sent to your email.'),
  //             ),
  //           );
  //         }
  //       }
  //       context.push(
  //         '/otp?email=${Uri.encodeComponent(_emailController.text.trim())}',
  //       );
  //     }
  //   } catch (e) {
  //     print(e.toString());
  //     if (mounted) {
  //       String errorMessage =
  //           'Unable to send verification code. Please try again.';
  //       if (e.toString().contains('rate limit')) {
  //         errorMessage =
  //             'Too many attempts. Please wait a few minutes before trying again.';
  //       } else if (e.toString().contains('Invalid email')) {
  //         errorMessage = 'Please enter a valid email address.';
  //       } else if (e.toString().contains('over_email_send_rate_limit')) {
  //         errorMessage =
  //             'Too many attempts. Please wait a few minutes before trying again';
  //       } else if (e.toString().toLowerCase().contains('no address')) {
  //         errorMessage = 'No internet connection. Please check your network.';
  //       }
  //       ScaffoldMessenger.of(context).showSnackBar(
  //         SnackBar(
  //           content: Text(errorMessage),
  //           backgroundColor: ShieldColors.urgentRed,
  //         ),
  //       );
  //     }
  //   } finally {
  //     if (mounted) setState(() => _isLoading = false);
  //   }
  // }
  Future<void> _handleOtpLogin() async {
    if (!_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => _isLoading = true);

    final isEmail = _method == OtpMethod.email;
    final email = _emailController.text.trim();
    final phone = _fullPhone;
    var legacyProfileExists = false;

    try {
      final authRepo = ref.read(authRepositoryProvider);

      // Detect legacy accounts that only stored the local number in
      // `profiles` so we can point the user at email sign-in instead of
      // silently failing (or creating a duplicate account).
      // if (!isEmail) {
      //   final existing = await authRepo.findProfileByPhone(
      //     dialCode: _dialCode,
      //     national: _phoneController.text,
      //   );
      //   legacyProfileExists = existing != null;
      // }

      await authRepo.sendOtp(
        email: isEmail ? email : null,
        phone: isEmail ? null : phone,
        allowSignup: false,
      );
      if (!mounted) return;

      final target = isEmail
          ? 'email=${Uri.encodeComponent(email)}'
          : 'phone=${Uri.encodeComponent(phone)}&dial=${Uri.encodeComponent(_dialCode)}';
      context.push('/otp?method=${_method.name}&signup=0&$target');
    } catch (e) {
      if (!mounted) return;
      final err = e.toString().toLowerCase();
      print(err);
      String msg = 'Unable to send verification code. Please try again.';
      if (err.contains('rate limit') ||
          err.contains('over_email_send_rate_limit') ||
          err.contains('over_sms_send_rate_limit')) {
        msg =
            'Too many attempts. Please wait a few minutes before trying again.';
      } else if (err.contains('invalid email')) {
        msg = 'Please enter a valid email address.';
      } else if (err.contains('invalid phone') ||
          err.contains('phone_provider')) {
        msg =
            'Could not send SMS to this number. Check the number and country code.';
      } else if (err.contains('no address') ||
          err.contains('socketexception')) {
        msg = 'No internet connection. Please check your network.';
      } else if (err.contains('signups not allowed') ||
          err.contains('otp_disabled')) {
        if (legacyProfileExists) {
          msg =
              'This number is on an existing account that is not yet linked '
              'for SMS sign-in. Sign in with email and verify this number.';
        } else {
          msg = isEmail
              ? 'No account found for this email. Please sign up.'
              : 'No account found for this number. Sign in with email, or sign up.';
        }
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: ShieldColors.urgentRed,
          action: legacyProfileExists && !isEmail
              ? SnackBarAction(
                  label: 'Use email',
                  textColor: Colors.white,
                  onPressed: () {
                    if (mounted) setState(() => _method = OtpMethod.email);
                  },
                )
              : null,
        ),
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  InputDecoration _fieldDecoration({
    required String hint,
    required Widget prefix,
  }) => InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(
      fontSize: 13,
      color: Color(0xFFAAAAAA),
      letterSpacing: 0.5,
    ),
    prefixIcon: prefix,
    prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
    contentPadding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0xFFDDDDDD)),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0xFF00796B), width: 1.5),
    ),
  );

  Widget _methodToggle() {
    Widget tab(OtpMethod m, IconData icon, String label) {
      final selected = _method == m;
      return Expanded(
        child: GestureDetector(
          onTap: () {
            if (_method == m) return;
            setState(() => _method = m);
            _formKey.currentState?.reset();
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: selected ? ShieldColors.activeTeal : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 18,
                  color: selected ? Colors.white : Colors.grey.shade700,
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: selected ? Colors.white : Colors.grey.shade700,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.7),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFDDDDDD)),
      ),
      child: Row(
        children: [
          tab(OtpMethod.email, Icons.email_outlined, 'Email'),
          tab(OtpMethod.sms, Icons.sms_outlined, 'SMS'),
        ],
      ),
    );
  }

  Widget _emailField() => TextFormField(
    key: const ValueKey('email'),
    controller: _emailController,
    keyboardType: TextInputType.emailAddress,
    autofillHints: const [AutofillHints.email],
    textInputAction: TextInputAction.done,
    onFieldSubmitted: (_) => _handleOtpLogin(),
    inputFormatters: [
      TextInputFormatter.withFunction(
        (old, nw) => nw.copyWith(text: nw.text.toLowerCase()),
      ),
      FilteringTextInputFormatter.deny(RegExp(r'\s')),
    ],
    validator: (v) {
      if (v == null || v.trim().isEmpty)
        return 'Please enter your email address';
      if (!RegExp(r'^[\w\-.+]+@([\w-]+\.)+[\w-]{2,}$').hasMatch(v.trim())) {
        return 'Please enter a valid email address';
      }
      return null;
    },
    decoration: _fieldDecoration(
      hint: 'EMAIL ADDRESS',
      prefix: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Icon(
          Icons.email_outlined,
          color: Colors.grey.shade600,
          size: 25,
        ),
      ),
    ),
  );

  Widget _phoneField() => TextFormField(
    key: const ValueKey('phone'),
    controller: _phoneController,
    keyboardType: TextInputType.phone,
    autofillHints: const [AutofillHints.telephoneNumberNational],
    textInputAction: TextInputAction.done,
    onFieldSubmitted: (_) => _handleOtpLogin(),
    inputFormatters: [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(15),
    ],
    validator: (v) {
      final digits = (v ?? '').replaceFirst(RegExp(r'^0+'), '');
      if (digits.isEmpty) return 'Please enter your phone number';
      if (digits.length < 6 || digits.length > 14) {
        return 'Please enter a valid phone number';
      }
      if (_dialCode == '+1' && !RegExp(r'^[6-9]\d{9}$').hasMatch(digits)) {
        return 'Enter a valid 10-digit mobile number';
      }
      return null;
    },
    decoration: _fieldDecoration(
      hint: 'PHONE NUMBER',
      prefix: CountryCodePicker(
        initialSelection: 'US',
        favorite: const ['US', 'GB', 'AE'],
        showFlag: true,
        showDropDownButton: true,
        padding: const EdgeInsets.only(left: 4),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
        searchDecoration: const InputDecoration(hintText: 'Search country'),
        onChanged: (c) => _dialCode = c.dialCode ?? '+1',
        onInit: (c) => _dialCode = c?.dialCode ?? '+1',
      ),
    ),
  );

  // Email + Password login
  Future<void> _handlePasswordLogin() async {
    if (_emailController.text.trim().isEmpty ||
        _passwordController.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter email and password.')),
      );
      return;
    }
    setState(() => _isLoading = true);
    try {
      final authRepo = ref.read(authRepositoryProvider);
      await authRepo.signInWithPassword(
        _emailController.text.trim(),
        _passwordController.text.trim(),
      );
      final prefs = await SharedPreferences.getInstance();
      await authRepo.syncEmailToProfile();

      //await prefs.setBool('is_logged_in', true);
      // final storage = const FlutterSecureStorage();
      final storage = const FlutterSecureStorage(
        aOptions: AndroidOptions(encryptedSharedPreferences: true),
        iOptions: IOSOptions(
          accessibility: KeychainAccessibility.first_unlock,
          // ✅ This ensures token persists after logout and is accessible on first unlock
        ),
      );
      await storage.write(key: 'biometric_login_enabled', value: 'true');
      if (mounted) {
        // Session is now set — load profile and navigate
        ref.invalidate(currentUserProfileProvider);
        final profile = await ref.read(currentUserProfileProvider.future);
        if (profile != null && mounted) {
          //   await  PulseService().broadcastPulse(null);

          final matchedRole = ShieldRole.values.firstWhere(
            (r) => r.name == profile.role,
            orElse: () => ShieldRole.none,
          );
          ref.read(userRoleProvider.notifier).setRole(matchedRole);
          if (mounted) {
            context.go('/dashboard');
          }
        } else if (mounted) {
          context.go('/role-selection');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Login failed: ${e.toReadableMessage()}'),
            backgroundColor: ShieldColors.urgentRed,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // return Scaffold(
    //   appBar: AppBar(title: const Text('Sign In'), centerTitle: true),
    //   body: SingleChildScrollView(
    //     padding: const EdgeInsets.all(24.0),
    //     child: Column(
    //       children: [
    //         const SizedBox(height: 40),
    //         const Icon(
    //           Icons.lock_person_outlined,
    //           size: 80,
    //           color: ShieldColors.activeTeal,
    //         ),
    //         const SizedBox(height: 24),
    //         Text(
    //           'Welcome Back',
    //           style: Theme.of(
    //             context,
    //           ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
    //         ),
    //         const SizedBox(height: 32),
    //
    //         // Toggle buttons
    //         Container(
    //           decoration: BoxDecoration(
    //             color: Colors.grey.shade200,
    //             borderRadius: BorderRadius.circular(12),
    //           ),
    //           child: Row(
    //             children: [
    //               Expanded(
    //                 child: GestureDetector(
    //                   onTap: () => setState(() => _usePasswordLogin = false),
    //                   child: Container(
    //                     padding: const EdgeInsets.symmetric(vertical: 12),
    //                     decoration: BoxDecoration(
    //                       color: !_usePasswordLogin
    //                           ? ShieldColors.activeTeal
    //                           : Colors.transparent,
    //                       borderRadius: BorderRadius.circular(12),
    //                     ),
    //                     child: Text(
    //                       'OTP Login',
    //                       textAlign: TextAlign.center,
    //                       style: TextStyle(
    //                         color: !_usePasswordLogin
    //                             ? Colors.white
    //                             : Colors.grey.shade600,
    //                         fontWeight: FontWeight.bold,
    //                       ),
    //                     ),
    //                   ),
    //                 ),
    //               ),
    //               Expanded(
    //                 child: GestureDetector(
    //                   onTap: () => setState(() => _usePasswordLogin = true),
    //                   child: Container(
    //                     padding: const EdgeInsets.symmetric(vertical: 12),
    //                     decoration: BoxDecoration(
    //                       color: _usePasswordLogin
    //                           ? ShieldColors.activeTeal
    //                           : Colors.transparent,
    //                       borderRadius: BorderRadius.circular(12),
    //                     ),
    //                     child: Text(
    //                       'Password Login',
    //                       textAlign: TextAlign.center,
    //                       style: TextStyle(
    //                         color: _usePasswordLogin
    //                             ? Colors.white
    //                             : Colors.grey.shade600,
    //                         fontWeight: FontWeight.bold,
    //                       ),
    //                     ),
    //                   ),
    //                 ),
    //               ),
    //             ],
    //           ),
    //         ),
    //         const SizedBox(height: 24),
    //
    //         // Email field
    //         TextField(
    //           controller: _emailController,
    //           decoration: const InputDecoration(
    //             labelText: 'EMAIL ADDRESS',
    //             prefixIcon: Icon(Icons.email_outlined),
    //           ),
    //           keyboardType: TextInputType.emailAddress,
    //         ),
    //         const SizedBox(height: 16),
    //
    //         // Password field — only show in password mode
    //         if (_usePasswordLogin) ...[
    //           TextField(
    //             controller: _passwordController,
    //             obscureText: _obscurePassword,
    //             decoration: InputDecoration(
    //               labelText: 'PASSWORD',
    //               prefixIcon: const Icon(Icons.lock_outline),
    //               suffixIcon: IconButton(
    //                 icon: Icon(
    //                   _obscurePassword
    //                       ? Icons.visibility_outlined
    //                       : Icons.visibility_off_outlined,
    //                 ),
    //                 onPressed: () =>
    //                     setState(() => _obscurePassword = !_obscurePassword),
    //               ),
    //             ),
    //           ),
    //           const SizedBox(height: 8),
    //           // Forgot password
    //           // Align(
    //           //   alignment: Alignment.centerRight,
    //           //   child: TextButton(
    //           //     onPressed: () {
    //           //       // TODO: handle forgot password
    //           //     },
    //           //     child: const Text('Forgot Password?'),
    //           //   ),
    //           // ),
    //         ],
    //
    //         const SizedBox(height: 24),
    //
    //         // Login button
    //         SizedBox(
    //           width: double.infinity,
    //           child: ElevatedButton(
    //             onPressed: _isLoading
    //                 ? null
    //                 : _usePasswordLogin
    //                 ? _handlePasswordLogin
    //                 : _handleOtpLogin,
    //             child: _isLoading
    //                 ? const SizedBox(
    //                     width: 20,
    //                     height: 20,
    //                     child: CircularProgressIndicator(
    //                       color: Colors.white,
    //                       strokeWidth: 2,
    //                     ),
    //                   )
    //                 : Text(
    //                     _usePasswordLogin ? 'SIGN IN' : 'SEND VERIFICATION PIN',
    //                   ),
    //           ),
    //         ),
    //
    //         // Biometric
    //         if (_biometricLoginAvailable) ...[
    //           const SizedBox(height: 24),
    //           Row(
    //             children: const [
    //               Expanded(child: Divider()),
    //               Padding(
    //                 padding: EdgeInsets.symmetric(horizontal: 16),
    //                 child: Text('OR', style: TextStyle(color: Colors.grey)),
    //               ),
    //               Expanded(child: Divider()),
    //             ],
    //           ),
    //           const SizedBox(height: 24),
    //           IconButton(
    //             onPressed: () {
    //               debugPrint('BIOMETRIC BUTTON TAPPED'); // ← add this
    //               _loginWithBiometrics();
    //             },
    //             icon: const Icon(
    //               Icons.fingerprint,
    //               size: 48,
    //               color: ShieldColors.activeTeal,
    //             ),
    //             tooltip: 'Biometric Sign In',
    //           ),
    //           const Text(
    //             'Use Biometrics',
    //             style: TextStyle(color: ShieldColors.activeTeal),
    //           ),
    //         ],
    //       ],
    //     ),
    //   ),
    // );
    return Scaffold(
      backgroundColor: Colors.grey.shade50, // o
      body: Form(
        key: _formKey,
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                ShieldColors.activeTeal, // teal top
                ShieldColors.activeTeal.withOpacity(0.5), // teal top
                Colors.grey.shade100, // off-white bottom
                Colors.grey.shade50, // o// off-white bottom
              ],
            ),
          ),
          child: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                children: [
                  const SizedBox(height: 64),

                  // App Icon
                  Container(
                    width: 150,
                    height: 140,
                    decoration: BoxDecoration(
                      //   color: Colors.white.withOpacity(0.25),
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Image.asset("assets/logo.png"),
                  ),

                  const SizedBox(height: 18),

                  // Title
                  const Text(
                    'Welcome Back',
                    style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF1A1A1A),
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Sign in to continue',
                    style: TextStyle(fontSize: 14, color: Colors.black),
                  ),

                  const SizedBox(height: 30),

                  // White card area
                  Container(
                    //padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      //   color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.06),
                          blurRadius: 16,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const SizedBox(height: 20),

                        // Email field
                        // TextFormField(
                        //   controller: _emailController,
                        //   validator: (value) {
                        //     if (value == null || value.trim().isEmpty) {
                        //       return 'Please enter your email address';
                        //     }
                        //
                        //     final emailRegex = RegExp(
                        //       r'^[\w\-.]+@([\w-]+\.)+[\w-]{2,4}$',
                        //     );
                        //
                        //     if (!emailRegex.hasMatch(value.trim())) {
                        //       return 'Please enter a valid email address';
                        //     }
                        //
                        //     return null;
                        //   },
                        //   keyboardType: TextInputType.emailAddress,
                        //   decoration: InputDecoration(
                        //     hintText: 'EMAIL ADDRESS',
                        //     hintStyle: const TextStyle(
                        //       fontSize: 13,
                        //       color: Color(0xFFAAAAAA),
                        //       letterSpacing: 0.5,
                        //     ),
                        //     prefixIcon: Icon(
                        //       Icons.email_outlined,
                        //       color: Colors.grey.shade600,
                        //       size: 25,
                        //     ),
                        //     contentPadding: const EdgeInsets.symmetric(
                        //       vertical: 14,
                        //       horizontal: 12,
                        //     ),
                        //     enabledBorder: OutlineInputBorder(
                        //       borderRadius: BorderRadius.circular(10),
                        //       borderSide: const BorderSide(
                        //         color: Color(0xFFDDDDDD),
                        //       ),
                        //     ),
                        //     focusedBorder: OutlineInputBorder(
                        //       borderRadius: BorderRadius.circular(10),
                        //       borderSide: const BorderSide(
                        //         color: Color(0xFF00796B),
                        //         width: 1.5,
                        //       ),
                        //     ),
                        //   ),
                        // ),
                        _methodToggle(),
                        const SizedBox(height: 16),
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 220),
                          child: _method == OtpMethod.email
                              ? _emailField()
                              : _phoneField(),
                        ),
                        const SizedBox(height: 16),

                        // Send OTP button
                        SizedBox(
                          height: 50,
                          child: ElevatedButton(
                            onPressed: _isLoading ? null : _handleOtpLogin,
                            style: ElevatedButton.styleFrom(
                              backgroundColor: ShieldColors.activeTeal,
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                              elevation: 0,
                            ),
                            child: _isLoading
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      color: Colors.white,
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Text(
                                    'SEND VERIFICATION PIN',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: 0.8,
                                    ),
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 24),
                  if (_biometricLoginAvailable) ...[
                    // OR divider
                    Row(
                      children: [
                        Expanded(
                          child: Divider(
                            color: Colors.grey.shade400,
                            thickness: 0.5,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Text(
                            'OR',
                            style: TextStyle(
                              color: Colors.grey.shade500,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Divider(
                            color: Colors.grey.shade400,
                            thickness: 0.5,
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 20),

                    // Biometrics
                    GestureDetector(
                      onTap: _loginWithBiometrics,
                      child: Column(
                        children: [
                          Icon(
                            Icons.fingerprint,
                            size: 48,
                            color: const Color(0xFF00796B),
                          ),
                          const SizedBox(height: 6),
                          const Text(
                            'Use Biometrics',
                            style: TextStyle(
                              color: Color(0xFF00796B),
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 32),

                  // Sign up link
                  GestureDetector(
                    onTap: () => context.push('/register'),

                    child: RichText(
                      text: const TextSpan(
                        style: TextStyle(
                          fontSize: 13,
                          color: Color(0xFF777777),
                        ),
                        children: [
                          TextSpan(
                            text: "Don't have an account? ",
                            style: TextStyle(
                              color: Colors.black,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          TextSpan(
                            text: 'Sign Up',
                            style: TextStyle(
                              color: Color(0xFF00796B),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 32),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
// lib/core/utils/supabase_exception.dart

extension SupabaseExceptionMessage on Object {
  String toReadableMessage() {
    final error = toString();
    if (error.contains('429') ||
        error.contains('over_email_send_rate_limit') ||
        error.contains('over_request_rate_limit') ||
        error.contains('For security purposes')) {
      // Extract seconds if present
      final match = RegExp(r'after (\d+) seconds').firstMatch(error);
      if (match != null) {
        final seconds = match.group(1);
        return 'Please wait $seconds seconds before trying again.';
      }
      return 'Too many attempts. Please wait a moment and try again.';
    }
    // PostgrestException — DB errors
    if (this is PostgrestException) {
      final e = this as PostgrestException;
      print(e);
      switch (e.code) {
        case '23505':
          return 'This record already exists.';
        case '23503':
          return 'Related record not found.';
        case '23502':
          return 'Required field is missing.';
        case '42501':
          return 'You don\'t have permission to do this.';
        case 'PGRST116':
          return 'Record not found.';
        case 'over_email_send_rate_limit':
          return 'Too many emails sent. Please wait a few minutes and try again.';

        default:
          return e.message;
      }
    }

    // AuthException — login/signup errors
    if (this is AuthException) {
      final e = this as AuthException;
      print(e);
      switch (e.message) {
        case 'Invalid login credentials':
          return 'Incorrect email or password.';
        case 'Email not confirmed':
          return 'Please verify your email first.';
        case 'User already registered':
          return 'An account with this email already exists.';
        case 'Password should be at least 6 characters':
          return 'Password must be at least 6 characters.';

        // ── Rate limit cases ──────────────────────────────────
        case 'Email rate limit exceeded':
        case 'over_email_send_rate_limit':
          return 'Too many emails sent. Please wait a few minutes and try again.';
        case 'over_request_rate_limit':
          return 'Too many requests. Please slow down and try again.';
        case 'For security purposes, you can only request this after':
          return 'Please wait before requesting another email.';
        // ─────────────────────────────────────────────────────

        default:
          // Catch rate limit messages that come as dynamic strings
          if (e.message.contains('rate limit') ||
              e.message.contains('after') ||
              e.message.contains('seconds')) {
            return 'Too many attempts. Please wait a moment and try again.';
          }
          return e.message;
      }
    }

    // StorageException — file upload errors
    if (this is StorageException) {
      final e = this as StorageException;
      return e.message;
    }

    // Network / timeout
    if (error.contains('SocketException') ||
        error.contains('NetworkException')) {
      return 'No internet connection. Please check your network.';
    }
    if (error.contains('TimeoutException')) {
      return 'Request timed out. Please try again.';
    }

    // Fallback
    return 'Something went wrong. Please try again.';
  }
}
