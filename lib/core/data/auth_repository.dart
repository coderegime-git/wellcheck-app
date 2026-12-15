import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../services/referral_service.dart';
import 'phone_utils.dart';

part 'auth_repository.g.dart';

class AuthRepository {
  final SupabaseClient _supabase;

  AuthRepository(this._supabase);

  // Magic Link Registration / Login
  Future<void> signInWithMagicLink(String email, String password) async {
    //
    final referralCode = await ReferralService.instance.getReferralCode();
    await _supabase.auth.signInWithOtp(
      email: email,
      //  password: password,
      emailRedirectTo: 'io.supabase.wellcheck://login-callback/',
      data: {'referral_code': referralCode},
    );
  }

  // Future<void> sendOtp({String? email, String? phone}) async {
  //   assert((email != null) != (phone != null), 'Provide either email or phone');
  //   final auth = Supabase.instance.client.auth;
  //   if (email != null) {
  //     await auth.signInWithOtp(email: email);
  //   } else {
  //     await auth.signInWithOtp(phone: phone); // E.164, e.g. +919876543210
  //   }
  // }
  Future<void> sendOtp({
    String? email,
    String? phone,
    bool allowSignup = true,
  }) async {
    assert((email != null) != (phone != null), 'Provide either email or phone');
    final auth = Supabase.instance.client.auth;
    if (email != null) {
      await auth.signInWithOtp(email: email, shouldCreateUser: allowSignup);
    } else {
      await auth.signInWithOtp(phone: phone, shouldCreateUser: allowSignup);
    }
  }

  Future<void> requestPhoneChange(String e164Phone) async {
    await Supabase.instance.client.auth.updateUser(
      UserAttributes(phone: e164Phone),
    );
  }

  Future<void> verifyPhoneChange(
    String e164Phone,
    String token, {
    String countryCode = '',
  }) async {
    final client = Supabase.instance.client;
    print(e164Phone);
    print("ddsds");

    await client.auth.verifyOTP(
      type: OtpType.phoneChange,
      phone: e164Phone,
      token: token,
    );
    final user = client.auth.currentUser;
    if (user == null) throw Exception('Phone verification failed');
    await syncPhoneToProfile(e164Phone, countryCode: countryCode);
  }

  /// Requests an email-change confirmation for the signed-in user.
  Future<void> requestEmailChange(String newEmail) async {
    await Supabase.instance.client.auth.updateUser(
      UserAttributes(email: newEmail),
    );
  }

  /// Completes an email change with the code sent to the new address.
  Future<void> verifyEmailChange(String newEmail, String token) async {
    await Supabase.instance.client.auth.verifyOTP(
      type: OtpType.emailChange,
      email: newEmail,
      token: token,
    );
    await syncEmailToProfile();
  }

  /// Looks for a profile that already owns this number, regardless of whether
  /// it was stored as E.164 or as a bare national number.
  Future<Map<String, dynamic>?> findProfileByPhone({
    required String dialCode,
    required String national,
  }) async {
    final variants = PhoneNumberUtils.lookupVariants(
      dialCode: dialCode,
      national: national,
    );
    if (variants.isEmpty) return null;

    try {
      final rows = await _supabase
          .from('profiles')
          .select('id, phone, full_name')
          .inFilter('phone', variants)
          .limit(1);
      if (rows.isEmpty) return null;
      return rows.first;
    } catch (e) {
      // RLS may hide other profiles; treat that as "no match" and let the
      // normal auth flow decide.
      debugPrint('findProfileByPhone failed: $e');
      return null;
    }
  }

  Future<void> syncEmailToProfile() async {
    final user = _supabase.auth.currentUser;
    final email = (user?.email ?? '').trim();
    if (user == null || email.isEmpty) return;

    try {
      final updated = await _supabase
          .from('profiles')
          .update({'email': email})
          .eq('id', user.id)
          .select('id');
      // No profile row yet (e.g. first sign-in before profile setup).
      if (updated.isEmpty) {
        await _supabase.from('profiles').upsert({
          'id': user.id,
          'email': email,
        }, onConflict: 'id');
      }
    } catch (e) {
      debugPrint('syncEmailToProfile failed: $e');
    }
  }

  /// Mirrors the verified E.164 phone onto the signed-in user's profile row.
  Future<void> syncPhoneToProfile(
    String e164Phone, {
    String countryCode = '',
  }) async {
    final user = _supabase.auth.currentUser;
    if (user == null) return;

    final normalized = e164Phone.trim();
    if (normalized.isEmpty) return;

    final payload = <String, dynamic>{'id': user.id, 'phone': normalized};
    if (countryCode.isNotEmpty) payload['country_code'] = countryCode;

    try {
      await _supabase.from('profiles').upsert(payload, onConflict: 'id');
    } on PostgrestException catch (e) {
      // The `country_code` column may not be deployed yet. Never let that
      // break sign-in; store the E.164 number (which embeds the code).
      if (countryCode.isEmpty || (e.code != 'PGRST204' && e.code != '42703')) {
        rethrow;
      }
      await _supabase.from('profiles').upsert({
        'id': user.id,
        'phone': normalized,
      }, onConflict: 'id');
    }
  }

  // Future<void> signInWithMagicLink(
  //   String email,
  //   String password,
  //   bool isSms,
  //   String phone,
  // ) async {
  //   final referralCode = await ReferralService.instance.getReferralCode();
  //   await _supabase.auth.signInWithOtp(
  //     email: isSms ? null : email,
  //     phone: isSms ? phone : null,
  //     //  password: password,
  //     emailRedirectTo: 'io.supabase.wellcheck://login-callback/',
  //     data: {'referral_code': referralCode},
  //   );
  // }

  Future<void> signInWithPassword(String email, String password) async {
    await _supabase.auth.signInWithPassword(
      email: email,
      password: password,
      // emailRedirectTo: 'io.supabase.wellcheck://login-callback/',
    );
  }

  Future<void> verifyPhoneOtp(String phone, String token) async {
    print(phone);
    print("phone");
    await Supabase.instance.client.auth.verifyOTP(
      phone: phone,
      token: token,
      type: OtpType.sms,
    );
  }

  // Verify PIN
  Future<void> verifyOTP(String email, String token) async {
    await _supabase.auth.verifyOTP(
      type: OtpType.email,
      email: email,
      token: token,
    );
  }

  // Future<void> verifyOTP({
  //   required String email,
  //   required String phone,
  //   required String token,
  //   required bool isSms,
  // }) async {
  //   print("hhjhj");
  //   await _supabase.auth.verifyOTP(
  //     type: isSms ? OtpType.sms : OtpType.email,
  //     email: isSms ? null : email,
  //     phone: isSms ? phone : null,
  //     token: token,
  //   );
  // }

  Future<void> createFamilyWithRole(
    String familyName,
    String roleString,
  ) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) throw Exception('User not logged in');

    // 1. Insert Family
    final familyResponse = await _supabase
        .from('families')
        .insert({'name': familyName})
        .select('id')
        .single();

    final familyId = familyResponse['id'];

    // 2. Assign root leader
    await _supabase.from('family_members').insert({
      'family_id': familyId,
      'user_id': userId,
      'role': roleString,
      'status': 'active', // Leader is instantly active
    });
  }

  // Generate a secure 6-digit invite code
  Future<String> createInviteCode(String familyId, String roleString) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) throw Exception('User not logged in');

    final random = Random();
    String code = (100000 + random.nextInt(900000)).toString();

    await _supabase.from('family_invites').insert({
      'family_id': familyId,
      'code': code,
      'role': roleString,
      'created_by': userId,
    });

    return code;
  }

  Future<Map<String, dynamic>?> findProfileByEmail(String email) async {
    return await Supabase.instance.client
        .from('profiles')
        .select('id')
        .ilike('email', email.trim())
        .maybeSingle();
  }

  // Join a shield using a 6-digit code via the secure RPC function
  Future<void> joinFamilyWithPin(String code) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) throw Exception('User not logged in');

    await _supabase.rpc('join_family_with_code', params: {'invite_code': code});
  }

  // Stream current user auth state
  Stream<AuthState> get authStateChanges => _supabase.auth.onAuthStateChange;
}

@riverpod
AuthRepository authRepository(Ref ref) {
  return AuthRepository(Supabase.instance.client);
}

final sessionProvider = FutureProvider<Session?>((ref) async {
  // Give Supabase time to restore session from shared_preferences
  final completer = Completer<Session?>();

  final subscription = Supabase.instance.client.auth.onAuthStateChange.listen((
    data,
  ) {
    if (!completer.isCompleted) {
      completer.complete(data.session);
    }
  });

  // Timeout after 3 seconds — if no event, session is truly null
  Future.delayed(const Duration(seconds: 3), () {
    if (!completer.isCompleted) {
      completer.complete(Supabase.instance.client.auth.currentSession);
    }
  });

  final session = await completer.future;
  subscription.cancel();
  return session;
});
