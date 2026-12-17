import 'package:country_code_picker/country_code_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:well_check_v3/core/data/auth_repository.dart';
import 'package:well_check_v3/core/data/phone_utils.dart';
import 'package:well_check_v3/core/data/user_profile_provider.dart';
import 'package:well_check_v3/core/design/shield_theme.dart';

enum ContactVerificationType { phone, email }

/// Verifies the contact channel that is missing on an account.
///
/// * Email sign-in users get asked for a phone number, verified against the
///   `auth.users` phone-change OTP and written to `profiles.phone` as E.164.
/// * Phone sign-in users get asked for an email, verified with the
///   email-change OTP sent to the new address.
class ContactVerificationScreen extends ConsumerStatefulWidget {
  const ContactVerificationScreen({
    super.key,
    required this.type,
    this.nextPath = '/dashboard',
    this.initialPhone,
    this.initialDialCode,
    this.initialCountryCode,
  });

  final ContactVerificationType type;
  final String nextPath;
  final String? initialPhone;
  final String? initialDialCode;
  final String? initialCountryCode;

  @override
  ConsumerState<ContactVerificationScreen> createState() =>
      _ContactVerificationScreenState();
}

class _ContactVerificationScreenState
    extends ConsumerState<ContactVerificationScreen> {
  final _formKey = GlobalKey<FormState>();
  final _valueController = TextEditingController();
  final _pinController = TextEditingController();

  bool _isLoading = false;
  bool _codeSent = false;
  String _dialCode = '+1';
  String _submittedPhone = '';
  String _submittedEmail = '';
  String? _fieldError;

  bool get _isPhone => widget.type == ContactVerificationType.phone;

  @override
  void initState() {
    super.initState();
    if (_isPhone) {
      _dialCode = widget.initialDialCode ?? '+1';
      final prefill = widget.initialPhone?.trim() ?? '';
      if (prefill.isNotEmpty) {
        _valueController.text = prefill;
        // Number was already entered on the profile screen: send the code now.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _sendCode();
        });
      }
    }
  }

  void _showFieldError(String message) {
    setState(() => _fieldError = message);
    _formKey.currentState?.validate();
  }

  @override
  void dispose() {
    _valueController.dispose();
    _pinController.dispose();
    super.dispose();
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: ShieldColors.urgentRed),
    );
  }

  void _goNext() => context.go(widget.nextPath);

  // Future<void> _sendCode() async {
  //   _fieldError = null;
  //   if (!_formKey.currentState!.validate()) return;
  //   FocusScope.of(context).unfocus();
  //   setState(() => _isLoading = true);
  //
  //   final authRepo = ref.read(authRepositoryProvider);
  //   final user = Supabase.instance.client.auth.currentUser;
  //
  //   try {
  //     if (_isPhone) {
  //       final national = PhoneNumberUtils.withoutLeadingZero(
  //         PhoneNumberUtils.digitsOnly(_valueController.text),
  //       );
  //       final e164 = PhoneNumberUtils.toE164(_dialCode, national);
  //       if (!PhoneNumberUtils.isE164(e164)) {
  //         _showError('Please enter a valid phone number.');
  //         return;
  //       }
  //
  //       // Already verified on this account — nothing to do.
  //       final currentPhone = user?.phone;
  //       if (currentPhone != null &&
  //           currentPhone.replaceAll(RegExp(r'\D'), '') ==
  //               e164.replaceAll(RegExp(r'\D'), '')) {
  //         _goNext();
  //         return;
  //       }
  //
  //       // Never link a number that belongs to a different account.
  //       final existing = await authRepo.findProfileByPhone(
  //         dialCode: _dialCode,
  //         national: national,
  //       );
  //       if (!mounted) return;
  //       if (existing != null && existing['id'] != user?.id) {
  //         _showError(
  //           'This number is already linked to another WellCheck account. '
  //           "Sign in with that account's email to verify it.",
  //         );
  //         return;
  //       }
  //
  //       _submittedPhone = e164;
  //       await authRepo.requestPhoneChange(e164);
  //       if (!mounted) return;
  //       setState(() => _codeSent = true);
  //       ScaffoldMessenger.of(context).showSnackBar(
  //         SnackBar(content: Text('Verification code sent to $e164.')),
  //       );
  //       // } else {
  //       //   final email = _valueController.text.trim().toLowerCase();
  //       //   if (email == (user?.email ?? '').toLowerCase()) {
  //       //     _goNext();
  //       //     return;
  //       //   }
  //       //
  //       //   _submittedEmail = email;
  //       //   await authRepo.requestEmailChange(email);
  //       //   if (!mounted) return;
  //       //   setState(() => _codeSent = true);
  //       //   ScaffoldMessenger.of(context).showSnackBar(
  //       //     SnackBar(content: Text('Verification code sent to $email.')),
  //       //   );
  //       // }
  //     } else {
  //       final user = Supabase.instance.client.auth.currentUser;
  //       final email = _valueController.text.trim().toLowerCase();
  //       // if (email == (user?.email ?? '').toLowerCase()) {
  //       //   _goNext();
  //       //   return;
  //       // }
  //
  //       // Never link an email that belongs to a different account.
  //       final existing = await authRepo.findProfileByEmail(email);
  //       if (!mounted) return;
  //       if (existing != null && existing['id'] != user?.id) {
  //         _showError(
  //           'This email is already linked to another WellCheck account. '
  //           'Sign in with that account to verify it.',
  //         );
  //         return;
  //       }
  //
  //       _submittedEmail = email;
  //       await authRepo.requestEmailChange(email);
  //       ref.invalidate(currentUserProfileProvider);
  //       if (mounted) _goNext();
  //     }
  //   } catch (e) {
  //     debugPrint('Contact verification send failed: $e');
  //     if (!mounted) return;
  //     final err = e.toString().toLowerCase();
  //     String msg = _isPhone
  //         ? 'Could not send the code. Check the number and try again.'
  //         : 'Could not send the code to this email.';
  //     if (err.contains('already') || err.contains('registered')) {
  //       msg = _isPhone
  //           ? 'This number is already in use by another account. Use a different number.'
  //           : 'This email is already in use by another account. Use a different email.';
  //     } else if (err.contains('rate limit')) {
  //       msg = 'Too many attempts. Please wait a few minutes.';
  //     } else if (err.contains('no address') ||
  //         err.contains('socketexception')) {
  //       msg = 'No internet connection. Please check your network.';
  //     }
  //     _showError(msg);
  //   } finally {
  //     if (mounted) setState(() => _isLoading = false);
  //   }
  // }
  Future<void> _sendCode() async {
    _fieldError = null;
    if (!_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => _isLoading = true);

    final authRepo = ref.read(authRepositoryProvider);
    final user = Supabase.instance.client.auth.currentUser;

    try {
      if (_isPhone) {
        final national = PhoneNumberUtils.withoutLeadingZero(
          PhoneNumberUtils.digitsOnly(_valueController.text),
        );
        final e164 = PhoneNumberUtils.toE164(_dialCode, national);
        if (!PhoneNumberUtils.isE164(e164)) {
          _showFieldError('Please enter a valid phone number.');
          return;
        }

        // Already verified on this account: nothing to do. A number that is
        // on file but unconfirmed (or stored without the leading `+`) still
        // needs the OTP, otherwise the account can never become verified.
        final currentPhone = user?.phone;
        if (currentPhone != null &&
            user?.phoneConfirmedAt != null &&
            PhoneNumberUtils.isE164(currentPhone) &&
            PhoneNumberUtils.digitsOnly(currentPhone) ==
                PhoneNumberUtils.digitsOnly(e164)) {
          _goNext();
          return;
        }

        // Never link a number that belongs to a different account.
        final existing = await authRepo.findProfileByPhone(
          dialCode: _dialCode,
          national: national,
        );
        if (!mounted) return;
        if (existing != null && existing['id'] != user?.id) {
          _showFieldError(
            'This number is already linked to another Well-Check account. '
            "Sign in with that account's email, or use a different phone number.",
          );
          return;
        }

        _submittedPhone = e164;
        await authRepo.requestPhoneChange(e164);
        if (!mounted) return;
        setState(() => _codeSent = true);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Verification code sent to $e164.')),
        );
      } else {
        final email = _valueController.text.trim().toLowerCase();

        // Already the verified email on this account: nothing to do.
        if (email == (user?.email ?? '').toLowerCase()) {
          _goNext();
          return;
        }

        // Never link an email that belongs to a different account.
        final existing = await authRepo.findProfileByEmail(email);
        if (!mounted) return;
        if (existing != null && existing['id'] != user?.id) {
          _showFieldError(
            'This email is already linked to another Well-Check account. '
            'Sign in with that account, or use a different email.',
          );
          return;
        }

        _submittedEmail = email;
        await authRepo.requestEmailChange(email);
        if (!mounted) return;
        setState(() => _codeSent = true);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Verification code sent to $email.')),
        );
      }
    } catch (e) {
      debugPrint('Contact verification send failed: $e');
      if (!mounted) return;
      final err = e.toString().toLowerCase();

      // Exists in auth.users but has no matching profiles row.
      if (err.contains('already') || err.contains('registered')) {
        _showFieldError(
          _isPhone
              ? 'This number is already in use by another account. Use a different number.'
              : 'This email is already in use by another account. Use a different email.',
        );
        return;
      }

      String msg = _isPhone
          ? 'Could not send the code. Check the number and try again.'
          : 'Could not send the code to this email.';
      if (err.contains('rate limit')) {
        msg = 'Too many attempts. Please wait a few minutes.';
      } else if (err.contains('no address') ||
          err.contains('socketexception')) {
        msg = 'No internet connection. Please check your network.';
      }
      _showError(msg);
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _verifyCode() async {
    final token = _pinController.text.trim();
    if (token.length < 8) {
      _showError('Please enter the code sent to you.');
      return;
    }

    setState(() => _isLoading = true);
    final authRepo = ref.read(authRepositoryProvider);

    try {
      if (_isPhone) {
        await authRepo.verifyPhoneChange(
          _submittedPhone,
          token,
          countryCode: _dialCode,
        );
      } else {
        await authRepo.verifyEmailChange(_submittedEmail, token);
      }
    } catch (e) {
      debugPrint('Contact verification failed: $e');
      if (!mounted) return;
      final err = e.toString().toLowerCase();
      if (!_isPhone &&
          (err.contains('email_change') || err.contains('confirmation'))) {
        _showError(
          'Open the confirmation link we sent to $_submittedEmail, then continue.',
        );
      } else {
        _showError('Verification failed. Check the code and try again.');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Widget _valueField() {
    if (_isPhone) {
      return TextFormField(
        controller: _valueController,
        keyboardType: TextInputType.phone,
        autofillHints: const [AutofillHints.telephoneNumberNational],
        enabled: !_codeSent,
        textInputAction: TextInputAction.done,
        onFieldSubmitted: (_) => _codeSent ? _verifyCode() : _sendCode(),
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(15),
        ],
        validator: (value) {
          final national = PhoneNumberUtils.withoutLeadingZero(
            PhoneNumberUtils.digitsOnly(value ?? ''),
          );
          if (national.isEmpty) return 'Please enter your phone number';
          if (national.length < 6) return 'Please enter a valid phone number';
          if (_dialCode == '+1' &&
              !RegExp(r'^[6-9]\d{9}$').hasMatch(national)) {
            return 'Enter a valid 10-digit mobile number';
          }
          if (_fieldError != null) return _fieldError;
          return null;
        },
        decoration: InputDecoration(
          errorMaxLines: 3,
          labelText: _codeSent ? 'PHONE NUMBER (SENT)' : 'PHONE NUMBER',
          prefixIcon: _codeSent
              ? const Icon(Icons.phone_outlined)
              : CountryCodePicker(
                  initialSelection:
                      widget.initialCountryCode ??
                      widget.initialDialCode ??
                      'US',
                  favorite: const ['US', 'GB', 'AE'],
                  showFlag: true,
                  showDropDownButton: true,
                  padding: EdgeInsets.zero,
                  textStyle: const TextStyle(fontWeight: FontWeight.w600),
                  dialogBackgroundColor: Theme.of(
                    context,
                  ).scaffoldBackgroundColor,
                  searchDecoration: const InputDecoration(
                    hintText: 'Search country',
                  ),
                  onChanged: (c) {
                    print(c.name);
                    if (_fieldError != null) setState(() => _fieldError = null);
                    _dialCode = c.dialCode ?? '+1';
                  },
                  onInit: (c) => _dialCode = c?.dialCode ?? '+1',
                ),
        ),
      );
    }

    return TextFormField(
      controller: _valueController,
      keyboardType: TextInputType.emailAddress,
      autofillHints: const [AutofillHints.email],
      enabled: !_codeSent,
      textInputAction: TextInputAction.done,
      onFieldSubmitted: (_) => _codeSent ? _verifyCode() : _sendCode(),
      inputFormatters: [
        TextInputFormatter.withFunction(
          (old, nw) => nw.copyWith(text: nw.text.toLowerCase()),
        ),
        FilteringTextInputFormatter.deny(RegExp(r'\s')),
      ],

      validator: (value) {
        final email = value?.trim() ?? '';
        if (email.isEmpty) return 'Please enter your email address';
        if (!RegExp(r'^[\w\-.+]+@([\w-]+\.)+[\w-]{2,}$').hasMatch(email)) {
          return 'Please enter a valid email address';
        }
        if (_fieldError != null) return _fieldError;
        return null;
      },
      onChanged: (_) {
        if (_fieldError != null) setState(() => _fieldError = null);
      },
      decoration: const InputDecoration(
        labelText: 'EMAIL ADDRESS',
        errorMaxLines: 3,
        prefixIcon: Icon(Icons.email_outlined),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final title = _isPhone ? 'Verify Your Phone' : 'Verify Your Email';
    final subtitle = _isPhone
        ? 'Add a phone number with its country code so your family shield can reach you. We will text you a code.'
        : 'Add an email address so you can sign in and recover your account. We will email you a code.';

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        centerTitle: true,
        automaticallyImplyLeading: false,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 12),
              Icon(
                _isPhone
                    ? Icons.phone_iphone_rounded
                    : Icons.mark_email_read_outlined,
                size: 56,
                color: ShieldColors.activeTeal,
              ),
              const SizedBox(height: 20),
              Text(
                subtitle,
                style: const TextStyle(
                  color: ShieldColors.textLabel,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 28),
              _valueField(),
              const SizedBox(height: 20),
              if (!_codeSent)
                ElevatedButton(
                  onPressed: _isLoading ? null : _sendCode,
                  style: ElevatedButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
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
                      : const Text('SEND CODE'),
                )
              else ...[
                TextField(
                  controller: _pinController,
                  keyboardType: TextInputType.number,
                  maxLength: 8,
                  textAlign: TextAlign.center,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: const TextStyle(
                    letterSpacing: 8,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                  decoration: const InputDecoration(
                    labelText: '8-DIGIT CODE',
                    prefixIcon: Icon(Icons.password_outlined),
                  ),
                ),
                const SizedBox(height: 8),
                ElevatedButton(
                  onPressed: _isLoading ? null : _verifyCode,
                  style: ElevatedButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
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
                      : const Text('VERIFY & CONTINUE'),
                ),
                const SizedBox(height: 8),
                Center(
                  child: TextButton(
                    onPressed: _isLoading
                        ? null
                        : () {
                            setState(() => _codeSent = false);
                            _pinController.clear();
                          },
                    child: Text(
                      _isPhone
                          ? 'Change number or resend code'
                          : 'Change email or resend code',
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Center(
                child: TextButton(
                  onPressed: _isLoading ? null : _goNext,
                  child: const Text('Skip for now'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
