import 'package:flutter_test/flutter_test.dart';
import 'package:slim4k/services/quota_service.dart';
import 'package:slim4k/services/app_update_service.dart';

void main() {
  group('QuotaService Unit Tests', () {
    test('Default 10 TB quota calculations and constants', () {
      expect(QuotaService.defaultQuotaTb, 10.0);
      expect(QuotaService.defaultQuotaBytes, 10 * 1024 * 1024 * 1024 * 1024);
      expect(QuotaService.defaultQuotaBytes, 10995116277760);
    });

    test('Quota metrics percentage and remaining TB calculation', () {
      final quota = QuotaService();
      
      // Initial state
      expect(quota.quotaLimitTb, 10.0);
      expect(quota.isQuotaExceeded, isFalse);
      expect(quota.formattedPercentage, '0.0%');
    });

    test('TB calculation conversions', () {
      const oneTbBytes = 1024 * 1024 * 1024 * 1024; // 1,099,511,627,776 bytes

      // Test conversion helper formula
      final tb = oneTbBytes / 1099511627776.0;
      expect(tb, 1.0);

      // 5 TB converted
      const fiveTbBytes = 5 * oneTbBytes;
      expect(fiveTbBytes / 1099511627776.0, 5.0);

      // 10 TB converted
      const tenTbBytes = 10 * oneTbBytes;
      expect(tenTbBytes / 1099511627776.0, 10.0);
    });

    test('Exceeded quota detection boundary', () {
      const tenTbBytes = 10 * 1024 * 1024 * 1024 * 1024;
      const slightlyOver = tenTbBytes + 1024;

      expect(slightlyOver >= tenTbBytes, isTrue);
      expect(tenTbBytes >= tenTbBytes, isTrue);
      expect((tenTbBytes - 1) >= tenTbBytes, isFalse);
    });

    test('Default 5.0 GB Trial Quota & Dynamic Remote Ceiling from Firestore', () {
      expect(QuotaService.trialLimitBytes, 5 * 1024 * 1024 * 1024);
      expect(QuotaService.defaultTrialLimitGb, 5.0);

      expect(QuotaService.trialHardLimitBytes, 5 * 1024 * 1024 * 1024);
      expect(QuotaService.defaultTrialHardLimitGb, 5.0);

      final quota = QuotaService();
      // Initially 0 bytes processed against 5.0 GB default fallback:
      expect(quota.isHardLimitExceeded(additionalBytes: 2 * 1024 * 1024 * 1024), isFalse);
      expect(quota.isHardLimitExceeded(additionalBytes: (5 * 1024 * 1024 * 1024) - 1), isFalse);

      // Reaches or surpasses 5.0 GB:
      expect(quota.isHardLimitExceeded(additionalBytes: 5 * 1024 * 1024 * 1024), isTrue);
      expect(quota.isHardLimitExceeded(additionalBytes: 8 * 1024 * 1024 * 1024), isTrue);

      // Dynamically override from Firestore (e.g. 100.0 GB or custom limit):
      quota.setTrialLimitBytes(100 * 1024 * 1024 * 1024);
      expect(quota.currentTrialLimitBytes, 100 * 1024 * 1024 * 1024);
      expect(quota.trialLimitGb, 100.0);
      expect(quota.isHardLimitExceeded(additionalBytes: 75 * 1024 * 1024 * 1024), isFalse);
      expect(quota.isHardLimitExceeded(additionalBytes: 100 * 1024 * 1024 * 1024), isTrue);
    });

    test('Remote T&C token expansion reflects live trial limit', () {
      final quota = QuotaService();
      quota.setTrialLimitBytes(7 * 1024 * 1024 * 1024);
      final expanded = quota.expandTermsTokens(
        'Trial: {{trial_limit_gb}} GB • Plans: {{license_12tb_quota_tb}} TB / {{license_22tb_quota_tb}} TB',
      );
      expect(expanded, 'Trial: 7.0 GB • Plans: 12 TB / 22 TB');
      // Restore 5.0 GB default on singleton
      quota.setTrialLimitBytes(QuotaService.trialLimitBytes);
    });

    test('AppUpdateService version comparison logic', () {
      expect(AppUpdateService.currentAppVersion, equals('1.0.11'));
      expect(AppUpdateService().isVersionGreater('1.1.0', '1.0.11'), isTrue);
      expect(AppUpdateService().isVersionGreater('1.0.11', '1.0.11'), isFalse);
      expect(AppUpdateService().isVersionGreater('1.0.10', '1.0.11'), isFalse);
    });

    test('StudioPlan quota calculation and dynamic plans state', () {
      const plan = StudioPlan(
        id: 'plan_3yr_12tb',
        name: '12 TB Studio',
        badge: 'POPULAR',
        quotaTb: 12.0,
        validityDays: 1095,
        validityLabel: '3 Years',
        amount: 15999,
        discountedAmount: 11999,
        originalAmount: 19999,
      );
      expect(plan.quotaBytes, 12 * 1024 * 1024 * 1024 * 1024);

      final quota = QuotaService();
      quota.configureForTest(plans: const [plan]);
      expect(quota.plans.length, 1);
      expect(quota.plans.first.id, 'plan_3yr_12tb');
      expect(quota.plans.first.validityLabel, '3 Years');
    });

    test('PC-bound 5 GB trial persists across unpaid Google account switches', () {
      final quota = QuotaService();
      const oneGb = 1024 * 1024 * 1024;
      const fiveGb = 5 * oneGb;

      // PC has already used 4 GB across an earlier unpaid account
      quota.configureForTest(
        trialLimitBytes: fiveGb,
        pcTrialBytesUsed: 4 * oneGb,
        accountBytesSlimmed: 0,
        isLicenseActivated: false,
        licenseExpiresAt: null,
      );

      expect(quota.isTrialMode, isTrue);
      expect(quota.totalBytesSlimmed, 4 * oneGb);
      expect(quota.isTrialExceeded, isFalse);
      expect(quota.isHardLimitExceeded(additionalBytes: 512 * 1024 * 1024), isFalse);
      expect(quota.isHardLimitExceeded(additionalBytes: oneGb), isTrue);
    });

    test('Google account trial exhaustion follows user to fresh PC', () {
      final quota = QuotaService();
      const fiveGb = 5 * 1024 * 1024 * 1024;

      // Brand-new PC (0 PC trial used), but Google account already slimmed 5 GB
      quota.configureForTest(
        trialLimitBytes: fiveGb,
        pcTrialBytesUsed: 0,
        accountBytesSlimmed: fiveGb,
        isLicenseActivated: false,
        licenseExpiresAt: null,
      );

      expect(quota.isTrialMode, isTrue);
      expect(quota.totalBytesSlimmed, fiveGb);
      expect(quota.isTrialExceeded, isTrue);
      expect(quota.isHardLimitExceeded(additionalBytes: 1), isTrue);
    });

    test('Active paid Google account isolates PC trial and enforces expiresAt', () {
      final quota = QuotaService();
      const oneTb = 1024 * 1024 * 1024 * 1024;
      const fiveGb = 5 * 1024 * 1024 * 1024;

      // PC trial is full (5 GB), but signed-in Google account has active 12 TB plan
      quota.configureForTest(
        trialLimitBytes: fiveGb,
        pcTrialBytesUsed: fiveGb,
        accountBytesSlimmed: oneTb,
        quotaLimitBytes: 12 * oneTb,
        isLicenseActivated: true,
        licenseExpiresAt: DateTime.now().add(const Duration(days: 365)),
        activePlanId: 'plan_3yr_12tb',
        activePlanName: '12 TB Studio',
      );

      expect(quota.isLicenseActivated, isTrue);
      expect(quota.isLicenseExpired, isFalse);
      expect(quota.isTrialMode, isFalse);
      expect(quota.totalBytesSlimmed, oneTb);
      expect(quota.isQuotaExceeded, isFalse);
      expect(quota.activePlanName, '12 TB Studio');

      // Once expiresAt is in the past, plan lapses back cleanly
      quota.configureForTest(
        licenseExpiresAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      expect(quota.isLicenseExpired, isTrue);
      expect(quota.isLicenseActivated, isFalse);
      expect(quota.isTrialMode, isTrue);
      expect(quota.isQuotaExceeded, isTrue);

      // Reset singleton cleanly
      quota.configureForTest(
        trialLimitBytes: QuotaService.trialLimitBytes,
        pcTrialBytesUsed: 0,
        accountBytesSlimmed: 0,
        quotaLimitBytes: QuotaService.defaultQuotaBytes,
        isLicenseActivated: false,
        licenseExpiresAt: null,
        plans: const [],
      );
    });
  });
}
