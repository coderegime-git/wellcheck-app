import 'package:country_code_picker/country_code_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/core/data/auth_repository.dart';
import 'package:url_launcher/url_launcher.dart';

enum OtpMethod { email, sms }

class RegistrationScreen extends ConsumerStatefulWidget {
  const RegistrationScreen({super.key});

  @override
  ConsumerState<RegistrationScreen> createState() => _RegistrationScreenState();
}

class _RegistrationScreenState extends ConsumerState<RegistrationScreen> {
  //final _emailController = TextEditingController();
  bool _isLoading = false;
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _phoneController = TextEditingController();
  OtpMethod _method = OtpMethod.email;
  String _dialCode = '+1';

  @override
  void dispose() {
    _emailController.dispose();
    _phoneController.dispose();
    super.dispose();
  }

  String get _fullPhone =>
      '$_dialCode${_phoneController.text.replaceAll(RegExp(r'\D'), '').replaceFirst(RegExp(r'^0+'), '')}';

  Future<void> _launchUrl(String url) async {
    try {
      final uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    } catch (e) {
      print(e.toString());
    }
  }

  // Future<void> _handleRegister() async {
  //   setState(() => _isLoading = true);
  //   try {
  //     if (_formKey.currentState!.validate()) {
  //       final authRepo = ref.read(authRepositoryProvider);
  //       await authRepo.signInWithMagicLink(_emailController.text.trim(), '');
  //
  //       if (mounted) {
  //         ScaffoldMessenger.of(context).showSnackBar(
  //           const SnackBar(
  //             content: Text('Registration PIN sent to your email.'),
  //           ),
  //         );
  //         // Force navigate to OTP verification view with the email payload
  //         context.push(
  //           '/otp?email=${Uri.encodeComponent(_emailController.text.trim())}',
  //         );
  //       }
  //     }
  //   } catch (e) {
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
  Future<void> _handleRegister() async {
    if (!_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => _isLoading = true);

    final isEmail = _method == OtpMethod.email;
    final email = _emailController.text.trim();
    final phone = _fullPhone;

    try {
      final authRepo = ref.read(authRepositoryProvider);

      // Legacy accounts may only hold the local number in `profiles`, so a
      // fresh SMS sign-up would create a second account for the same person.
      // Detect it and send them through email sign-in to link the number.
      if (!isEmail) {
        final existing = await authRepo.findProfileByPhone(
          dialCode: _dialCode,
          national: _phoneController.text,
        );
        if (existing != null) {
          if (!mounted) return;
          await showDialog<void>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Number already registered'),
              content: Text(
                'This number is already linked to an existing Well-Check '
                'account. Sign in with your email and we will verify and '
                'update this number instead of creating a new account.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel'),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.of(dialogContext).pop();
                    context.go('/login');
                  },
                  child: const Text('Sign in'),
                ),
              ],
            ),
          );
          return;
        }
      }

      await authRepo.sendOtp(
        email: isEmail ? email : null,
        phone: isEmail ? null : phone,
      );
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isEmail
                ? 'Verification code sent to your email.'
                : 'Verification code sent to $phone.',
          ),
        ),
      );

      final target = isEmail
          ? 'email=${Uri.encodeComponent(email)}'
          : 'phone=${Uri.encodeComponent(phone)}&dial=${Uri.encodeComponent(_dialCode)}';
      context.push('/otp?method=${_method.name}&$target');
    } catch (e) {
      if (!mounted) return;
      final err = e.toString().toLowerCase();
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
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg), backgroundColor: ShieldColors.urgentRed),
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Widget _buildEmailField() => TextFormField(
    key: const ValueKey('email'),
    controller: _emailController,
    keyboardType: TextInputType.emailAddress,
    autofillHints: const [AutofillHints.email],
    textInputAction: TextInputAction.done,
    onFieldSubmitted: (_) => _handleRegister(),
    inputFormatters: [
      TextInputFormatter.withFunction(
        (old, nw) => nw.copyWith(text: nw.text.toLowerCase()),
      ),
      FilteringTextInputFormatter.deny(RegExp(r'\s')),
    ],
    decoration: const InputDecoration(
      labelText: 'EMAIL ADDRESS',
      prefixIcon: Icon(Icons.email_outlined),
    ),
    validator: (v) {
      if (v == null || v.trim().isEmpty)
        return 'Please enter your email address';
      if (!RegExp(r'^[\w\-.+]+@([\w-]+\.)+[\w-]{2,}$').hasMatch(v.trim())) {
        return 'Please enter a valid email address';
      }
      return null;
    },
  );

  Widget _buildPhoneField() => TextFormField(
    key: const ValueKey('phone'),
    controller: _phoneController,
    keyboardType: TextInputType.phone,
    autofillHints: const [AutofillHints.telephoneNumberNational],
    textInputAction: TextInputAction.done,
    onFieldSubmitted: (_) => _handleRegister(),
    inputFormatters: [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(15),
    ],
    decoration: InputDecoration(
      labelText: 'PHONE NUMBER',
      prefixIcon: CountryCodePicker(
        initialSelection: 'US',
        favorite: const ['US', 'GB', 'AE'],
        showFlag: true,
        showDropDownButton: true,
        padding: EdgeInsets.zero,
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
        dialogBackgroundColor: Theme.of(context).scaffoldBackgroundColor,
        searchDecoration: const InputDecoration(hintText: 'Search country'),
        onChanged: (c) => _dialCode = c.dialCode ?? '+1',
        onInit: (c) => _dialCode = c?.dialCode ?? '+1',
      ),
    ),
    validator: (v) {
      final digits = (v ?? '').replaceFirst(RegExp(r'^0+'), '');
      if (digits.isEmpty) return 'Please enter your phone number';
      if (digits.length < 6 || digits.length > 14) {
        return 'Please enter a valid phone number';
      }
      // Stricter check for India
      if (_dialCode == '+1' && !RegExp(r'^[6-9]\d{9}$').hasMatch(digits)) {
        return 'Enter a valid 10-digit mobile number';
      }
      return null;
    },
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Create Your Shield'),
        centerTitle: true,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24.0),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Secure Your Family',
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: ShieldColors.activeTeal,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _method == OtpMethod.email
                    ? "We'll email you a code to set up your Shield. No password needed."
                    : "We'll text you a code to set up your Shield. No password needed.",
                style: const TextStyle(color: ShieldColors.textLabel),
              ),
              //  const SizedBox(height: 32),
              const SizedBox(height: 28),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<OtpMethod>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(
                      value: OtpMethod.email,
                      icon: Icon(Icons.email_outlined, size: 18),
                      label: Text('Email'),
                    ),
                    ButtonSegment(
                      value: OtpMethod.sms,
                      icon: Icon(Icons.sms_outlined, size: 18),
                      label: Text('SMS'),
                    ),
                  ],
                  selected: {_method},
                  onSelectionChanged: (s) {
                    setState(() => _method = s.first);
                    _formKey.currentState?.reset();
                  },
                ),
              ),
              const SizedBox(height: 24),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: _method == OtpMethod.email
                    ? _buildEmailField()
                    : _buildPhoneField(),
              ),
              const SizedBox(height: 8),
              Text(
                _method == OtpMethod.email
                    ? "We'll email you a code."
                    : "We'll text you a code. Message rates may apply.",
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 32),
              const SizedBox(height: 32),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _isLoading ? null : _handleRegister,
                  child: _isLoading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                      : Text(
                          _method == OtpMethod.email
                              ? 'EMAIL ME A CODE'
                              : 'TEXT ME A CODE',
                        ),
                ),
              ),
              const SizedBox(height: 24),
              Center(
                child: Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    const Text(
                      'By creating an account, you agree to our ',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    GestureDetector(
                      onTap: () => _launchUrl(
                        'https://well-check.com/terms-conditions/',
                      ),
                      child: const Text(
                        'Terms of Service',
                        style: TextStyle(
                          fontSize: 12,
                          color: ShieldColors.activeTeal,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                    const Text(
                      ' and ',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    GestureDetector(
                      onTap: () =>
                          _launchUrl('https://well-check.com/privacy-policy/'),
                      child: const Text(
                        'Privacy Policy',
                        style: TextStyle(
                          fontSize: 12,
                          color: ShieldColors.activeTeal,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                    const Text(
                      '.',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
