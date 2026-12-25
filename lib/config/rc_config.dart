import 'package:purchases_flutter/purchases_flutter.dart';

class RCConfig {
  // ⚠️  Replace with your production key before App Store / Play Store submission.
  //     Store platform keys separately if you have both iOS and Android apps.
  static const String apiKey = 'test_RkkbIScltWKRExGQlJRcyqVtfZg';

  // ── Entitlements ───────────────────────────────────────────────────────
  // Old entitlement names stay active for existing subscribers.
  static const String entitlementWellCheckPro = 'WellCheck Pro';
  static const String entitlementWellCheckPremium = 'WellCheck Premium';
  static const String entitlementAnnualRollout = 'Annual rollout';

  // Some old accounts may carry this spelling (with a space).
  static const String entitlementWellCheckPremiumAlt = 'Well Check Premium';

  static const Set<String> activeEntitlementIds = {
    entitlementWellCheckPro,
    entitlementWellCheckPremium,
    entitlementWellCheckPremiumAlt,
    entitlementAnnualRollout,
  };

  // ── Offerings ──────────────────────────────────────────────────────────
  static const String offeringDefault = 'default';
  static const String offeringAnnualRollout = 'annual_rollout';

  // ── Product identifiers ────────────────────────────────────────────────
  // Must match App Store Connect / Play Console.
  static const String productMonthly = 'monthly';
  static const String productPremiumMonthly = 'premium_monthly';
  static const String productBasicMonthly = 'com.wellcheck.monthly';
  static const String productPremiumYearly = 'wellcheck_premium_yearly';
  static const String productBasicYearly = 'wellcheck_basic_yearly';

  // ── Internal plan ids (old plans) ──────────────────────────────────────
  static const String planWellCheckPro = 'wellcheck_pro';
  static const String planWellCheckPremium = 'wellcheck_premium';

  /// True when the user has any active plan: an old entitlement or the new
  /// `Annual rollout` entitlement.
  static bool hasActiveSubscription(CustomerInfo? info) {
    if (info == null) return false;
    final active = info.entitlements.active;
    return active.keys.any(activeEntitlementIds.contains);
  }

  /// Active entitlements that represent a real plan.
  static Iterable<EntitlementInfo> activePlanEntitlements(CustomerInfo info) {
    final active = info.entitlements.active;
    return active.entries
        .where((e) => activeEntitlementIds.contains(e.key))
        .map((e) => e.value);
  }

  static bool isPremiumProduct(String productId) =>
      productId.toLowerCase().contains('premium');

  static bool isYearlyProduct(String productId) =>
      productId.toLowerCase().contains('yearly');

  /// The plan id sent to referral commission. New `Annual rollout` plans use
  /// the store product id; old plans keep their internal plan id.
  static String? commissionPlanId(CustomerInfo info) {
    final active = info.entitlements.active;
    final annual = active[entitlementAnnualRollout];
    if (annual != null && annual.productIdentifier.trim().isNotEmpty) {
      return annual.productIdentifier;
    }
    if (active.containsKey(entitlementWellCheckPremium) ||
        active.containsKey(entitlementWellCheckPremiumAlt)) {
      return planWellCheckPremium;
    }
    if (active.containsKey(entitlementWellCheckPro)) {
      return planWellCheckPro;
    }
    return null;
  }
}
