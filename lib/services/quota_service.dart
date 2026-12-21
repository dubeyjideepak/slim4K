import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/user_profile.dart';
import 'auth_service.dart';
import 'keychain_service.dart';

/// Dynamic commercial studio plan fetched from Firestore `global_pricing.plans`
class StudioPlan {
  final String id;
  final String name;
  final String badge;
  final double quotaTb;
  final int validityDays;
  final String validityLabel;
  final int amount;
  final int discountedAmount;
  final int originalAmount;
  final String cashfreeUrl;
  final String cashfreeOfferUrl;
  final int installment1Amount;
  final int installment2Amount;
  final int discountedInstallment1Amount;
  final int discountedInstallment2Amount;
  final String cashfreePartUrl;
  final String cashfreeOfferPartUrl;

  const StudioPlan({
    required this.id,
    required this.name,
    this.badge = '',
    required this.quotaTb,
    required this.validityDays,
    required this.validityLabel,
    required this.amount,
    required this.discountedAmount,
    required this.originalAmount,
    this.cashfreeUrl = '',
    this.cashfreeOfferUrl = '',
    this.installment1Amount = 0,
    this.installment2Amount = 0,
    this.discountedInstallment1Amount = 0,
    this.discountedInstallment2Amount = 0,
    this.cashfreePartUrl = '',
    this.cashfreeOfferPartUrl = '',
  });

  int get quotaBytes => (quotaTb * 1099511627776.0).round();
}

/// Single Terms & Conditions clause loaded remotely from Firestore `global_pricing`
class RemoteTermSection {
  final String number;
  final String title;
  final String hindiSummary;
  final String body;

  const RemoteTermSection({
    required this.number,
    required this.title,
    required this.hindiSummary,
    required this.body,
  });
}

/// Service managing the 10 TB Annual Video Slimming Quota and Usage Tracking
///
/// Features:
/// 1. Dual persistence: Keychain (hardware secure storage) + Firestore (cloud sync).
/// 2. Re-install resilient: Even if the application is deleted and reinstalled,
///    the client ID, quota limit, and total TBs slimmed are immediately restored
///    from the hardware Keychain and Firestore.
/// 3. Tamper-resistant reconciliation: Always enforces `max(keychain, local, cloud)`
///    so that rolling back local files or deleting directories cannot reset the quota counter.
class QuotaService extends ChangeNotifier {
  static final QuotaService _instance = QuotaService._internal();
  factory QuotaService() => _instance;
  QuotaService._internal();

  final KeychainService _keychain = KeychainService();

  static const String projectId = 'appactivations-f47d0';
  static const String apiKey = 'AIzaSyBp4GOH_XBhYgqNbRW9RpeIjUhFX7soWA4';
  static const String appId = 'slim4k';

  /// Standard 10 TB Annual Limit (10 TiB = 10 * 1024^4 bytes)
  static const int defaultQuotaBytes = 10 * 1024 * 1024 * 1024 * 1024; // 10,995,116,277,760
  static const double defaultQuotaTb = 10.0;

  /// Default 5.0 GB Free Trial Limit fallback (overridden dynamically by Firestore global_pricing)
  static const int trialLimitBytes = 5 * 1024 * 1024 * 1024; // 5,368,709,120
  static const double defaultTrialLimitGb = 5.0;

  /// Default 5.0 GB Hard Processing Ceiling fallback (overridden dynamically by Firestore global_pricing)
  static const int trialHardLimitBytes = 5 * 1024 * 1024 * 1024; // 5,368,709,120
  static const double defaultTrialHardLimitGb = 5.0;

  int _globalTrialLimitBytes = trialLimitBytes;
  int _trialLimitBytes = trialLimitBytes;
  int _pcTrialBytesUsed = 0;
  int _accountBytesSlimmed = 0;
  int _totalBytesSaved = 0;
  int _totalFilesSlimmed = 0;
  int _quotaLimitBytes = defaultQuotaBytes;
  DateTime? _firstSlimmedAt;
  DateTime? _lastSlimmedAt;
  bool _isInitialized = false;
  bool _isSyncing = false;

  bool _isLicenseActivated = false;
  String? _licenseKey;
  DateTime? _licenseExpiresAt;
  String? _activePlanId;
  String? _activePlanName;
  String? _currentUserEmail;

  List<String> _activeSeats = [];
  List<String> get activeSeats => _activeSeats;
  int _maxSeats = 1;
  int get maxSeats => _maxSeats;
  bool _isSeatLimitReached = false;
  bool get isSeatLimitReached => _isSeatLimitReached;
  String? _accountInvoiceId;
  String? get accountInvoiceId => _accountInvoiceId;
  String? _remoteTermsVersion;
  String? get termsVersion => _remoteTermsVersion;
  String? _remoteTermsNotice;
  String? get termsNotice => _remoteTermsNotice;
  String? _remoteTermsUpdatedAt;
  String? get termsUpdatedAt => _remoteTermsUpdatedAt;
  String? _remoteTermsBadge;
  String? get termsBadge => _remoteTermsBadge;
  String? _remoteTermsIntro;
  String? get termsIntro => _remoteTermsIntro;
  String? _remoteTermsDeclaration;
  String? get termsDeclaration => _remoteTermsDeclaration;
  List<RemoteTermSection> _remoteTermsSections = const [];
  List<RemoteTermSection> get termsSections => _remoteTermsSections;
  List<StudioPlan> _plans = const [];
  List<StudioPlan> get plans => _plans;
  String _cashfreePaymentUrl = 'https://payments.cashfree.com/forms?code=slim4k';
  String get cashfreePaymentUrl => _cashfreePaymentUrl;
  String _cashfreeOfferUrl = 'https://payments.cashfree.com/forms/slim4k-offer';
  String get cashfreeOfferUrl => _cashfreeOfferUrl;
  String _cashfreePartUrl = 'https://payments.cashfree.com/forms/slim4k-part';
  String get cashfreePartUrl => _cashfreePartUrl;
  String _cashfreeOfferPartUrl = 'https://payments.cashfree.com/forms/slim4k-offer-part';
  String get cashfreeOfferPartUrl => _cashfreeOfferPartUrl;
  bool _installmentEnabled = false;
  bool get installmentEnabled => _installmentEnabled;
  double _installmentInitialQuotaTb = 1.0;
  double get installmentInitialQuotaTb => _installmentInitialQuotaTb;
  int _installmentDueDays = 30;
  int get installmentDueDays => _installmentDueDays;

  // Active user installment state (populated from Firestore user_{email})
  String _paymentStatus = '';
  String get paymentStatus => _paymentStatus;
  int _installmentStage = 0;
  int get installmentStage => _installmentStage;
  int _remainingDue = 0;
  int get remainingDue => _remainingDue;
  int _totalPlanAmount = 0;
  int get totalPlanAmount => _totalPlanAmount;
  DateTime? _installmentDueDate;
  DateTime? get installmentDueDate => _installmentDueDate;
  double _fullPlanQuotaTb = 0.0;
  double get fullPlanQuotaTb => _fullPlanQuotaTb;
  int _fullPlanValidityDays = 0;
  int get fullPlanValidityDays => _fullPlanValidityDays;
  bool get isPartialPaid => _paymentStatus == 'PARTIAL_PAID' && _remainingDue > 0;
  String _payeeName = 'NeerTech Technologies';
  String get payeeName => _payeeName;
  String _upiId = '';
  String get upiId => _upiId;
  int _couponDiscount = 4000;
  int get couponDiscount => _couponDiscount;
  double _plan12TbQuotaTb = 12.0;
  double _plan22TbQuotaTb = 22.0;
  String _supportPhone = '+91 74588 29500';
  String get supportPhone => _supportPhone;
  String _supportEmail = 'techsupport@neertechtechnologies.in';
  String get supportEmail => _supportEmail;

  String _formatTrimmedNum(double val) =>
      val == val.roundToDouble() ? val.toStringAsFixed(0) : val.toStringAsFixed(1);

  /// Replaces dynamic placeholders inside remotely fetched T&C strings
  String expandTermsTokens(String raw) {
    final trialGbStr = trialLimitGb == trialLimitGb.roundToDouble()
        ? trialLimitGb.toStringAsFixed(1)
        : trialLimitGb.toStringAsFixed(2);
    return raw
        .replaceAll('{{trial_limit_gb}}', trialGbStr)
        .replaceAll('{{license_12tb_quota_tb}}', _formatTrimmedNum(_plan12TbQuotaTb))
        .replaceAll('{{license_22tb_quota_tb}}', _formatTrimmedNum(_plan22TbQuotaTb))
        .replaceAll('{{support_phone}}', _supportPhone)
        .replaceAll('{{support_email}}', _supportEmail);
  }

  // Getters
  /// Effective slimmed usage:
  /// - Trial Mode observes BOTH PC hardware trial usage and Google account trial usage (whichever is higher).
  /// - Active Paid Plan observes strictly the Google account's usage.
  int get totalBytesSlimmed =>
      isTrialMode ? max(_pcTrialBytesUsed, _accountBytesSlimmed) : _accountBytesSlimmed;
  int get pcTrialBytesUsed => _pcTrialBytesUsed;
  int get accountBytesSlimmed => _accountBytesSlimmed;
  int get totalBytesSaved => _totalBytesSaved;
  int get totalFilesSlimmed => _totalFilesSlimmed;
  int get quotaLimitBytes => _quotaLimitBytes;
  int get currentTrialLimitBytes => _trialLimitBytes;
  DateTime? get firstSlimmedAt => _firstSlimmedAt;
  DateTime? get lastSlimmedAt => _lastSlimmedAt;
  bool get isInitialized => _isInitialized;
  bool get isSyncing => _isSyncing;

  bool get isLicenseActivated => _isLicenseActivated && !isLicenseExpired;
  bool get isTrialMode => !isLicenseActivated;
  bool get isTrialExceeded => isTrialMode && (totalBytesSlimmed >= _trialLimitBytes);

  /// Checks if trial processing has surpassed the live processing ceiling
  bool isHardLimitExceeded({int additionalBytes = 0}) {
    if (!isTrialMode) return false;
    return (totalBytesSlimmed + additionalBytes) >= _trialLimitBytes;
  }
  bool get isLicenseExpired => _isLicenseActivated && _licenseExpiresAt != null && DateTime.now().isAfter(_licenseExpiresAt!);
  String? get licenseKey => _licenseKey;
  DateTime? get licenseExpiresAt => _licenseExpiresAt;
  String? get activePlanId => _activePlanId;
  String? get activePlanName => _activePlanName;

  double get trialLimitGb => _trialLimitBytes / (1024.0 * 1024.0 * 1024.0);
  double get trialUsedGb => totalBytesSlimmed / (1024.0 * 1024.0 * 1024.0);
  double get trialRemainingGb => max(0.0, trialLimitGb - trialUsedGb);

  // Calculated Metric Getters
  double get totalTbSlimmed => totalBytesSlimmed / 1099511627776.0;
  double get totalTbSaved => _totalBytesSaved / 1099511627776.0;
  double get quotaLimitTb => _quotaLimitBytes / 1099511627776.0;
  double get remainingTb => max(0.0, quotaLimitTb - totalTbSlimmed);
  int get remainingBytes => max(0, _quotaLimitBytes - totalBytesSlimmed);

  /// Percentage of quota consumed (0.0 to 100.0)
  double get usedPercentage {
    if (isTrialMode) {
      return (totalBytesSlimmed / _trialLimitBytes * 100.0).clamp(0.0, 100.0);
    }
    if (_quotaLimitBytes <= 0) return 0.0;
    return (totalBytesSlimmed / _quotaLimitBytes * 100.0).clamp(0.0, 100.0);
  }

  /// Whether the quota has been reached (trial limit, annual limit, or expired)
  bool get isQuotaExceeded => isTrialExceeded || isLicenseExpired || (isLicenseActivated && totalBytesSlimmed >= _quotaLimitBytes);

  /// Formatted strings for display
  String get formattedUsage => isTrialMode
      ? '${trialUsedGb.toStringAsFixed(2)} GB / ${trialLimitGb.toStringAsFixed(1)} GB (Trial)'
      : '${totalTbSlimmed.toStringAsFixed(2)} TB / ${quotaLimitTb.toStringAsFixed(1)} TB';

  String get formattedRemaining => isTrialMode
      ? '${trialRemainingGb.toStringAsFixed(2)} GB Trial remaining'
      : '${remainingTb.toStringAsFixed(2)} TB remaining';

  String get formattedPercentage => '${usedPercentage.toStringAsFixed(1)}%';

  Future<File> _getLocalCacheFile() async {
    Directory dir;
    try {
      dir = await getApplicationSupportDirectory();
    } catch (_) {
      try {
        dir = await getApplicationDocumentsDirectory();
      } catch (_) {
        dir = Directory.systemTemp;
      }
    }
    return File(p.join(dir.path, 'slim4k_quota_tracker.json'));
  }

  Future<File> _getSeenTermsFile() async {
    final cacheFile = await _getLocalCacheFile();
    return File(p.join(cacheFile.parent.path, 'slim4k_seen_terms.txt'));
  }

  /// Returns true when Firestore global_pricing advertises a newer terms_version than seen locally
  Future<bool> hasUnseenTermsUpdate() async {
    final version = _remoteTermsVersion?.trim() ?? '';
    if (version.isEmpty) return false;
    try {
      final f = await _getSeenTermsFile();
      if (!await f.exists()) return true;
      final seen = (await f.readAsString()).trim();
      return seen != version;
    } catch (_) {
      return false;
    }
  }

  /// Records the current Firestore terms_version as viewed by the user
  Future<void> markTermsVersionSeen() async {
    final version = _remoteTermsVersion?.trim() ?? '';
    if (version.isEmpty) return;
    try {
      final f = await _getSeenTermsFile();
      await f.parent.create(recursive: true);
      await f.writeAsString(version);
    } catch (_) {}
  }

  /// Initializes quota metrics by checking Keychain, local file cache, and Firestore
  Future<void> initialize({required String clientId}) async {
    final activeUserEmail = AuthService().currentUser?.email.trim().toLowerCase();
    _currentUserEmail = activeUserEmail;

    // 1. Read from Keychain
    final kcBytes = await _keychain.getBytesSlimmed() ?? 0;
    final kcPcTrial = await _keychain.getPcTrialBytesSlimmed();
    final kcSaved = await _keychain.getBytesSaved() ?? 0;
    final kcFiles = await _keychain.getFilesSlimmed() ?? 0;
    final kcFirst = await _keychain.getFirstSlimmedAt();
    final kcLast = await _keychain.getLastSlimmedAt();

    // 2. Read from local cache file
    int localBytes = 0;
    int? localPcTrial;
    int localSaved = 0;
    int localFiles = 0;
    bool localWasActivated = false;
    String? localUserEmail;
    DateTime? localFirst;
    DateTime? localLast;

    try {
      final file = await _getLocalCacheFile();
      if (await file.exists()) {
        final content = await file.readAsString();
        final json = jsonDecode(content) as Map<String, dynamic>;
        localBytes = json['bytes_slimmed'] as int? ?? 0;
        localPcTrial = json['pc_trial_bytes_used'] as int?;
        localSaved = json['bytes_saved'] as int? ?? 0;
        localFiles = json['files_count'] as int? ?? 0;
        localWasActivated = json['is_license_activated'] == true;
        localUserEmail = json['user_email']?.toString().trim().toLowerCase();
        if (json['first_slimmed_at'] != null) {
          localFirst = DateTime.tryParse(json['first_slimmed_at'].toString());
        }
        if (json['last_slimmed_at'] != null) {
          localLast = DateTime.tryParse(json['last_slimmed_at'].toString());
        }
      }
    } catch (e) {
      debugPrint('Error reading local quota cache: $e');
    }

    // Hardware PC trial counter (never reset on account switching)
    final legacyPcFallback = (!localWasActivated && kcPcTrial == null && localPcTrial == null)
        ? max(kcBytes, localBytes)
        : 0;
    _pcTrialBytesUsed = max(kcPcTrial ?? 0, max(localPcTrial ?? 0, legacyPcFallback));

    final sameCachedUser = activeUserEmail == null ||
        localUserEmail == null ||
        localUserEmail == activeUserEmail;
    _accountBytesSlimmed = sameCachedUser ? max(kcBytes, localBytes) : 0;
    _totalBytesSaved = sameCachedUser ? max(kcSaved, localSaved) : 0;
    _totalFilesSlimmed = sameCachedUser ? max(kcFiles, localFiles) : 0;
    _quotaLimitBytes = _trialLimitBytes;
    _firstSlimmedAt = kcFirst ?? localFirst;
    _lastSlimmedAt = kcLast ?? localLast;

    // 0. Fetch global trial policy, dynamic plans, and remote T&C from Firestore
    await fetchGlobalPricingPolicy();

    // 1. Sync PC hardware 5 GB trial usage from Firestore (never reads paid plans from PC doc)
    if (clientId.isNotEmpty) {
      await syncWithFirestore(clientId: clientId);
    }

    // 2. Load plan activation & usage strictly from signed-in Google user
    final user = AuthService().currentUser;
    if (user != null && user.isValid) {
      await syncWithGoogleAccount(user: user, clientId: clientId, refreshGlobalPolicy: false);
    } else {
      _isLicenseActivated = false;
      _licenseKey = null;
      _activePlanId = null;
      _activePlanName = null;
      _quotaLimitBytes = _trialLimitBytes;
    }

    _isInitialized = true;
    notifyListeners();
  }

  /// Sets trial limit dynamically (e.g. for testing or remote configuration)
  void setTrialLimitBytes(int bytes) {
    if (bytes > 0) {
      _trialLimitBytes = bytes;
      notifyListeners();
    }
  }

  /// Configures quota state in unit tests without touching Keychain or Firestore
  @visibleForTesting
  void configureForTest({
    int? trialLimitBytes,
    int? pcTrialBytesUsed,
    int? accountBytesSlimmed,
    int? quotaLimitBytes,
    bool? isLicenseActivated,
    DateTime? licenseExpiresAt,
    List<StudioPlan>? plans,
    String? activePlanId,
    String? activePlanName,
  }) {
    if (trialLimitBytes != null) _trialLimitBytes = trialLimitBytes;
    if (pcTrialBytesUsed != null) _pcTrialBytesUsed = pcTrialBytesUsed;
    if (accountBytesSlimmed != null) _accountBytesSlimmed = accountBytesSlimmed;
    if (quotaLimitBytes != null) _quotaLimitBytes = quotaLimitBytes;
    if (isLicenseActivated != null) _isLicenseActivated = isLicenseActivated;
    _licenseExpiresAt = licenseExpiresAt;
    if (plans != null) _plans = plans;
    _activePlanId = activePlanId;
    _activePlanName = activePlanName;
    notifyListeners();
  }

  int? _parseFirestoreInt(dynamic field) {
    if (field is! Map) return null;
    final iv = int.tryParse(field['integerValue']?.toString() ?? '');
    if (iv != null) return iv;
    final dv = (field['doubleValue'] as num?)?.round();
    if (dv != null) return dv;
    return int.tryParse(field['stringValue']?.toString() ?? '');
  }

  double? _parseFirestoreDouble(dynamic field) {
    if (field is! Map) return null;
    final dv = (field['doubleValue'] as num?)?.toDouble();
    if (dv != null) return dv;
    final iv = int.tryParse(field['integerValue']?.toString() ?? '')?.toDouble();
    if (iv != null) return iv;
    return double.tryParse(field['stringValue']?.toString() ?? '');
  }

  /// Fetches global trial limit policy and remote T&C metadata from Firestore global_pricing
  Future<void> fetchGlobalPricingPolicy() async {
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 5);
      final uri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/global_pricing?key=$apiKey',
      );
      final req = await client.getUrl(uri);
      final resp = await req.close();
      if (resp.statusCode == 200) {
        final body = await utf8.decoder.bind(resp).join();
        final doc = jsonDecode(body) as Map<String, dynamic>;
        final fields = doc['fields'] as Map<String, dynamic>? ?? {};

        final parsedBytes = _parseFirestoreInt(fields['default_trial_limit_bytes']) ??
            _parseFirestoreInt(fields['trial_limit_bytes']);
        final parsedGb = _parseFirestoreDouble(fields['trial_limit_gb']);

        int? resolvedTrialBytes;
        if (parsedBytes != null && parsedBytes > 0) {
          resolvedTrialBytes = parsedBytes;
        } else if (parsedGb != null && parsedGb > 0) {
          resolvedTrialBytes = (parsedGb * 1024 * 1024 * 1024).round();
        }

        if (resolvedTrialBytes != null && resolvedTrialBytes > 0) {
          _globalTrialLimitBytes = resolvedTrialBytes;
          _trialLimitBytes = resolvedTrialBytes;
          if (!_isLicenseActivated) {
            _quotaLimitBytes = resolvedTrialBytes;
          }
        }

        _remoteTermsVersion = fields['terms_version']?['stringValue']?.toString();
        _remoteTermsNotice = fields['terms_notice']?['stringValue']?.toString();
        _remoteTermsUpdatedAt = fields['terms_updated_at']?['stringValue']?.toString();
        _remoteTermsBadge = fields['terms_badge']?['stringValue']?.toString();
        _remoteTermsIntro = fields['terms_intro']?['stringValue']?.toString();
        _remoteTermsDeclaration = fields['terms_declaration']?['stringValue']?.toString();

        final q12 = _parseFirestoreDouble(fields['license_12tb_quota_tb']);
        if (q12 != null && q12 > 0) _plan12TbQuotaTb = q12;
        final q22 = _parseFirestoreDouble(fields['license_20tb_quota_tb']);
        if (q22 != null && q22 > 0) _plan22TbQuotaTb = q22;
        final sp = fields['support_phone']?['stringValue']?.toString();
        if (sp != null && sp.trim().isNotEmpty) _supportPhone = sp.trim();
        final se = fields['support_email']?['stringValue']?.toString();
        if (se != null && se.trim().isNotEmpty) _supportEmail = se.trim();
        final cfUrl = fields['cashfree_payment_url']?['stringValue']?.toString();
        if (cfUrl != null && cfUrl.trim().isNotEmpty) _cashfreePaymentUrl = cfUrl.trim();
        final cfOffer = fields['cashfree_offer_url']?['stringValue']?.toString();
        if (cfOffer != null && cfOffer.trim().isNotEmpty) _cashfreeOfferUrl = cfOffer.trim();
        final cfPart = fields['cashfree_part_url']?['stringValue']?.toString();
        if (cfPart != null && cfPart.trim().isNotEmpty) _cashfreePartUrl = cfPart.trim();
        final cfOfferPart = fields['cashfree_offer_part_url']?['stringValue']?.toString();
        if (cfOfferPart != null && cfOfferPart.trim().isNotEmpty) _cashfreeOfferPartUrl = cfOfferPart.trim();
        if (fields.containsKey('installment_enabled')) {
          _installmentEnabled = fields['installment_enabled']?['booleanValue'] == true;
        }
        final instQuota = _parseFirestoreDouble(fields['installment_initial_quota_tb']);
        if (instQuota != null && instQuota > 0) _installmentInitialQuotaTb = instQuota;
        final instDue = _parseFirestoreInt(fields['installment_due_days']);
        if (instDue != null && instDue > 0) _installmentDueDays = instDue;
        final payee = fields['payee_name']?['stringValue']?.toString();
        if (payee != null && payee.trim().isNotEmpty) _payeeName = payee.trim();
        final upi = fields['upi_id']?['stringValue']?.toString();
        if (upi != null && upi.trim().isNotEmpty) _upiId = upi.trim();
        final disc = _parseFirestoreInt(fields['coupon_discount']);
        if (disc != null && disc >= 0) _couponDiscount = disc;

        // Parse dynamic commercial plans from `global_pricing.plans[]`
        final rawPlans = fields['plans']?['arrayValue']?['values'];
        final parsedPlans = <StudioPlan>[];
        if (rawPlans is List) {
          for (var i = 0; i < rawPlans.length; i++) {
            final entry = rawPlans[i];
            final pf = entry is Map ? (entry['mapValue']?['fields'] as Map<String, dynamic>?) : null;
            if (pf == null) continue;
            final quotaTb = _parseFirestoreDouble(pf['quota_tb']) ?? 0;
            final validityDays = _parseFirestoreInt(pf['validity_days']) ?? 0;
            final amount = _parseFirestoreInt(pf['amount']) ?? 0;
            final discounted = _parseFirestoreInt(pf['discounted_amount']) ?? amount;
            final orig = _parseFirestoreInt(pf['original_amount']) ?? amount;
            final inst1 = _parseFirestoreInt(pf['installment_1_amount']) ?? (amount * 0.6).round();
            final inst2 = _parseFirestoreInt(pf['installment_2_amount']) ?? max(0, amount - inst1);
            final discInst1 = _parseFirestoreInt(pf['discounted_installment_1_amount']) ?? (discounted * 0.6).round();
            final discInst2 = _parseFirestoreInt(pf['discounted_installment_2_amount']) ?? max(0, discounted - discInst1);
            if (quotaTb <= 0 || validityDays <= 0 || amount <= 0) continue;
            parsedPlans.add(
              StudioPlan(
                id: pf['id']?['stringValue']?.toString().trim().isNotEmpty == true
                    ? pf['id']!['stringValue']!.toString().trim()
                    : 'plan_${i + 1}',
                name: pf['name']?['stringValue']?.toString().trim().isNotEmpty == true
                    ? pf['name']!['stringValue']!.toString().trim()
                    : '${_formatTrimmedNum(quotaTb)} TB Studio',
                badge: pf['badge']?['stringValue']?.toString().trim() ?? '',
                quotaTb: quotaTb,
                validityDays: validityDays,
                validityLabel: pf['validity_label']?['stringValue']?.toString().trim().isNotEmpty == true
                    ? pf['validity_label']!['stringValue']!.toString().trim()
                    : '$validityDays Days',
                amount: amount,
                discountedAmount: discounted > 0 ? discounted : amount,
                originalAmount: orig > 0 ? orig : amount,
                cashfreeUrl: pf['cashfree_url']?['stringValue']?.toString().trim() ?? _cashfreePaymentUrl,
                cashfreeOfferUrl: pf['cashfree_offer_url']?['stringValue']?.toString().trim() ?? _cashfreeOfferUrl,
                installment1Amount: inst1,
                installment2Amount: inst2,
                discountedInstallment1Amount: discInst1,
                discountedInstallment2Amount: discInst2,
                cashfreePartUrl: pf['cashfree_part_url']?['stringValue']?.toString().trim() ?? _cashfreePartUrl,
                cashfreeOfferPartUrl: pf['cashfree_offer_part_url']?['stringValue']?.toString().trim() ?? _cashfreeOfferPartUrl,
              ),
            );
          }
        }
        if (parsedPlans.isNotEmpty) {
          _plans = parsedPlans;
        }

        final rawSections = fields['terms_sections']?['arrayValue']?['values'];
        if (rawSections is List && rawSections.isNotEmpty) {
          final parsedSections = <RemoteTermSection>[];
          for (var i = 0; i < rawSections.length; i++) {
            final item = rawSections[i];
            final mapFields = item is Map ? (item['mapValue']?['fields'] as Map<String, dynamic>?) : null;
            if (mapFields == null) continue;
            final title = mapFields['title']?['stringValue']?.toString().trim() ?? '';
            final bodyText = mapFields['body']?['stringValue']?.toString().trim() ?? '';
            if (title.isEmpty && bodyText.isEmpty) continue;
            final numStr = mapFields['number']?['stringValue']?.toString().trim() ?? '';
            parsedSections.add(
              RemoteTermSection(
                number: numStr.isNotEmpty ? numStr : '${i + 1}',
                title: title,
                hindiSummary: mapFields['hindi_summary']?['stringValue']?.toString().trim() ?? '',
                body: bodyText,
              ),
            );
          }
          if (parsedSections.isNotEmpty) {
            _remoteTermsSections = parsedSections;
          }
        }
        notifyListeners();
      }
      client.close();
    } catch (e) {
      debugPrint('Error fetching global pricing policy: $e');
    }
  }

  /// Activates a Google-account-bound commercial plan using exact expiry from Firestore
  Future<void> activateLicense({
    required String licenseKey,
    int validityDays = 365,
    int? quotaBytes,
    DateTime? expiresAt,
    String? planId,
    String? planName,
  }) async {
    _isLicenseActivated = true;
    _licenseKey = licenseKey;
    _licenseExpiresAt = expiresAt ?? DateTime.now().add(Duration(days: validityDays));
    if (planId != null && planId.isNotEmpty) _activePlanId = planId;
    if (planName != null && planName.isNotEmpty) _activePlanName = planName;
    if (quotaBytes != null && quotaBytes > 0) {
      _quotaLimitBytes = quotaBytes;
    }
    await _keychain.setLicenseActivated(true);
    await _keychain.setLicenseKey(licenseKey);
    await _keychain.setLicenseExpiresAt(_licenseExpiresAt!);
    if (quotaBytes != null && quotaBytes > 0) {
      await _keychain.setQuotaLimitBytes(quotaBytes);
    }
    await _saveLocalCache();
    notifyListeners();
  }

  /// Records a successfully slimmed video:
  /// - In Trial Mode: increments BOTH the PC's 5 GB hardware trial counter and the Google account's counter.
  /// - In Paid Mode: increments ONLY the Google account's usage counter (PC trial stays separate).
  Future<void> recordSlimmedVideo({
    required int inputBytes,
    required int outputBytes,
    required String clientId,
  }) async {
    if (inputBytes <= 0) return;

    final now = DateTime.now();
    _accountBytesSlimmed += inputBytes;
    if (isTrialMode) {
      _pcTrialBytesUsed += inputBytes;
      await _keychain.setPcTrialBytesSlimmed(_pcTrialBytesUsed);
    }
    final saved = inputBytes - outputBytes;
    if (saved > 0) {
      _totalBytesSaved += saved;
    }
    _totalFilesSlimmed += 1;
    _firstSlimmedAt ??= now;
    _lastSlimmedAt = now;

    notifyListeners();

    // 1. Immediately save to Keychain
    await _keychain.setBytesSlimmed(_accountBytesSlimmed);
    await _keychain.setBytesSaved(_totalBytesSaved);
    await _keychain.setFilesSlimmed(_totalFilesSlimmed);
    await _keychain.setLastSlimmedAt(now);
    if (_firstSlimmedAt != null) {
      await _keychain.setFirstSlimmedAt(_firstSlimmedAt!);
    }

    // 2. Save to local cache file
    await _saveLocalCache();

    // 3. Sync to Firestore in background (if online)
    _syncToFirestoreBackground(clientId);
  }

  Future<void> _saveLocalCache() async {
    try {
      final file = await _getLocalCacheFile();
      await file.parent.create(recursive: true);
      final data = {
        'user_email': _currentUserEmail,
        'bytes_slimmed': _accountBytesSlimmed,
        'pc_trial_bytes_used': _pcTrialBytesUsed,
        'bytes_saved': _totalBytesSaved,
        'files_count': _totalFilesSlimmed,
        'quota_limit_bytes': _quotaLimitBytes,
        'is_license_activated': _isLicenseActivated,
        'license_key': _licenseKey,
        'license_expires_at': _licenseExpiresAt?.toIso8601String(),
        'plan_id': _activePlanId,
        'plan_name': _activePlanName,
        'first_slimmed_at': _firstSlimmedAt?.toIso8601String(),
        'last_slimmed_at': _lastSlimmedAt?.toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
      };
      await file.writeAsString(jsonEncode(data));
    } catch (e) {
      debugPrint('Error saving local quota cache: $e');
    }
  }

  void _syncToFirestoreBackground(String clientId) {
    Future.microtask(() async {
      try {
        if (clientId.isNotEmpty) {
          await syncWithFirestore(clientId: clientId);
        }
        final user = AuthService().currentUser;
        if (user != null && user.isValid) {
          await syncWithGoogleAccount(user: user, clientId: clientId);
        }
      } catch (e) {
        debugPrint('Background quota sync notice: $e');
      }
    });
  }

  /// Syncs PC-level 5 GB free trial bytes strictly from hardware client doc (`clientId`).
  /// Paid plans and licenses are managed solely on the Google account doc (`user_{email}`).
  Future<void> syncWithFirestore({required String clientId}) async {
    if (clientId.isEmpty) return;
    _isSyncing = true;

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);

      final uri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/$clientId?key=$apiKey',
      );

      final req = await client.getUrl(uri);
      final resp = await req.close();
      final body = await utf8.decoder.bind(resp).join();

      if (resp.statusCode == 200) {
        final doc = jsonDecode(body) as Map<String, dynamic>;
        final fields = doc['fields'] as Map<String, dynamic>? ?? {};

        final remoteTrialExplicit = _parseFirestoreInt(fields['trial_bytes_used']);
        final legacyPaidOnDevice = fields['is_license_activated']?['booleanValue'] == true;
        final remoteLegacyBytes = !legacyPaidOnDevice ? (_parseFirestoreInt(fields['bytes_slimmed']) ?? 0) : 0;
        final remotePcTrial = remoteTrialExplicit ?? remoteLegacyBytes;

        // Reconcile trial limit: strictly follow global_pricing unless admin explicitly flagged custom_trial_override
        if (fields['custom_trial_override']?['booleanValue'] == true) {
          final customTrialBytes = _parseFirestoreInt(fields['trial_limit_bytes']) ??
              _parseFirestoreInt(fields['default_trial_limit_bytes']);
          if (customTrialBytes != null && customTrialBytes > 0) {
            _trialLimitBytes = customTrialBytes;
          }
        } else {
          _trialLimitBytes = _globalTrialLimitBytes;
        }

        final forceCloud = fields['force_cloud_quota']?['booleanValue'] == true;
        final reconciledPcTrial = forceCloud ? remotePcTrial : max(_pcTrialBytesUsed, remotePcTrial);
        final changedLocally = reconciledPcTrial != _pcTrialBytesUsed;
        final changedRemotely = !forceCloud && (reconciledPcTrial > (remoteTrialExplicit ?? 0));

        _pcTrialBytesUsed = reconciledPcTrial;
        if (isTrialMode) {
          _quotaLimitBytes = _trialLimitBytes;
        }

        await _keychain.setPcTrialBytesSlimmed(_pcTrialBytesUsed);
        await _saveLocalCache();

        // Push PC trial counter back to Firestore if local was higher
        if (changedRemotely && _pcTrialBytesUsed > 0) {
          await _patchQuotaToFirestore(client, clientId);
        }

        if (changedLocally) {
          notifyListeners();
        }
      }

      client.close();
    } catch (e) {
      debugPrint('Quota Firestore sync offline/skipped: $e');
    } finally {
      _isSyncing = false;
      notifyListeners();
    }
  }

  Future<void> _patchQuotaToFirestore(HttpClient client, String clientId) async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final payload = {
      'fields': {
        'trial_bytes_used': {'integerValue': _pcTrialBytesUsed.toString()},
        'bytes_slimmed': {'integerValue': _pcTrialBytesUsed.toString()},
        'quota_limit_bytes': {'integerValue': _trialLimitBytes.toString()},
        'last_slimmed_at': {'stringValue': _lastSlimmedAt?.toIso8601String() ?? nowIso},
      }
    };

    const fieldsQuery = 'updateMask.fieldPaths=trial_bytes_used'
        '&updateMask.fieldPaths=bytes_slimmed'
        '&updateMask.fieldPaths=quota_limit_bytes'
        '&updateMask.fieldPaths=last_slimmed_at';

    // 1. Update /apps/slim4k/clients/{clientId}
    final uri1 = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/$clientId?$fieldsQuery&key=$apiKey',
    );
    final req1 = await client.patchUrl(uri1);
    req1.headers.contentType = ContentType.json;
    req1.write(jsonEncode(payload));
    final resp1 = await req1.close();
    await resp1.drain();

    // 2. Also update mirror /app_activations/{appId}_{clientId}
    final uri2 = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/app_activations/${appId}_$clientId?$fieldsQuery&key=$apiKey',
    );
    final req2 = await client.patchUrl(uri2);
    req2.headers.contentType = ContentType.json;
    req2.write(jsonEncode(payload));
    final resp2 = await req2.close();
    await resp2.drain();
  }

  /// Resets Google-account state on sign-out while preserving this PC's 5 GB hardware trial usage
  Future<void> resetForUserSwitch() async {
    _isLicenseActivated = false;
    _licenseKey = null;
    _licenseExpiresAt = null;
    _activePlanId = null;
    _activePlanName = null;
    _currentUserEmail = null;
    _accountBytesSlimmed = 0;
    _totalBytesSaved = 0;
    _totalFilesSlimmed = 0;
    _quotaLimitBytes = _globalTrialLimitBytes;
    _activeSeats = [];
    _isSeatLimitReached = false;
    _accountInvoiceId = null;
    _paymentStatus = '';
    _installmentStage = 0;
    _remainingDue = 0;
    _totalPlanAmount = 0;
    _installmentDueDate = null;
    _fullPlanQuotaTb = 0.0;
    _fullPlanValidityDays = 0;
    await _keychain.setLicenseActivated(false);
    await _keychain.setBytesSlimmed(0);
    await _keychain.setBytesSaved(0);
    await _keychain.setFilesSlimmed(0);
    await _keychain.setQuotaLimitBytes(_globalTrialLimitBytes);
    await _saveLocalCache();
    notifyListeners();
  }

  /// Refreshes global policy, hardware client quota, and signed-in Google user quota live from Firestore
  Future<void> refreshLiveStatus({required String clientId, UserProfile? user}) async {
    await fetchGlobalPricingPolicy();
    if (clientId.isNotEmpty) {
      await syncWithFirestore(clientId: clientId);
    }
    if (user != null && user.isValid) {
      await syncWithGoogleAccount(user: user, clientId: clientId, refreshGlobalPolicy: false);
    }
  }

  /// Synchronizes cumulative quota, plan validity, and active seats strictly from the user's Google Account
  Future<void> syncWithGoogleAccount({
    required UserProfile user,
    required String clientId,
    bool refreshGlobalPolicy = true,
  }) async {
    if (refreshGlobalPolicy) {
      await fetchGlobalPricingPolicy();
    }
    final normalizedEmail = user.email.trim().toLowerCase();
    final isSwitchingEmail = _currentUserEmail != null && _currentUserEmail != normalizedEmail;
    if (isSwitchingEmail) {
      _accountBytesSlimmed = 0;
      _totalBytesSaved = 0;
      _totalFilesSlimmed = 0;
    }
    _currentUserEmail = normalizedEmail;
    final emailDocId = AuthService.emailToDocId(user.email);
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 10);

      final uri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/user_$emailDocId?key=$apiKey',
      );

      final req = await client.getUrl(uri);
      final resp = await req.close();
      final body = await utf8.decoder.bind(resp).join();

      if (resp.statusCode == 200) {
        final doc = jsonDecode(body) as Map<String, dynamic>;
        final fields = doc['fields'] as Map<String, dynamic>? ?? {};

        final remoteBytes = _parseFirestoreInt(fields['bytes_slimmed']) ?? 0;
        final remoteSaved = _parseFirestoreInt(fields['bytes_saved']) ?? 0;
        final remoteFiles = _parseFirestoreInt(fields['files_count']) ?? 0;
        final isLicenseActive = fields['is_license_activated']?['booleanValue'] == true;
        final paymentStatus = fields['payment_status']?['stringValue']?.toUpperCase() ?? '';
        final hasPaidFlag = isLicenseActive || paymentStatus == 'PAID' || paymentStatus == 'SUCCESS';
        _paymentStatus = paymentStatus;
        _installmentStage = _parseFirestoreInt(fields['installment_stage']) ?? 0;
        _remainingDue = _parseFirestoreInt(fields['remaining_due']) ?? 0;
        _totalPlanAmount = _parseFirestoreInt(fields['total_plan_amount']) ?? 0;
        final dueDateStr = fields['installment_due_date']?['stringValue']?.toString();
        _installmentDueDate = dueDateStr != null && dueDateStr.isNotEmpty ? DateTime.tryParse(dueDateStr) : null;
        _fullPlanQuotaTb = _parseFirestoreDouble(fields['full_plan_quota_tb']) ?? 0.0;
        _fullPlanValidityDays = _parseFirestoreInt(fields['full_plan_validity_days']) ?? 0;

        final validityDays = _parseFirestoreInt(fields['validity_days']) ?? 365;
        final expiresAtStr = fields['expires_at']?['stringValue']?.toString() ??
            fields['license_expires_at']?['stringValue']?.toString();
        final activatedAtStr = fields['activated_at']?['stringValue']?.toString();
        DateTime? resolvedExpiresAt = expiresAtStr != null ? DateTime.tryParse(expiresAtStr) : null;
        if (resolvedExpiresAt == null && activatedAtStr != null) {
          final actAt = DateTime.tryParse(activatedAtStr);
          if (actAt != null) {
            resolvedExpiresAt = actAt.add(Duration(days: validityDays));
          }
        }
        final isNotExpired = resolvedExpiresAt == null || DateTime.now().isBefore(resolvedExpiresAt);
        final hasValidPlan = hasPaidFlag && isNotExpired;

        // Reconcile trial limit: follow global_pricing unless admin explicitly flagged custom_trial_override
        if (fields['custom_trial_override']?['booleanValue'] == true) {
          final customTrialBytes = _parseFirestoreInt(fields['trial_limit_bytes']) ??
              _parseFirestoreInt(fields['default_trial_limit_bytes']);
          if (customTrialBytes != null && customTrialBytes > 0) {
            _trialLimitBytes = customTrialBytes;
          }
        } else {
          _trialLimitBytes = _globalTrialLimitBytes;
        }

        final remoteQuota = hasValidPlan
            ? (_parseFirestoreInt(fields['quota_limit_bytes']) ?? defaultQuotaBytes)
            : _trialLimitBytes;

        final forceCloud = fields['force_cloud_quota']?['booleanValue'] == true;

        final reconciledBytes = forceCloud ? remoteBytes : max(_accountBytesSlimmed, remoteBytes);
        final reconciledSaved = forceCloud ? remoteSaved : max(_totalBytesSaved, remoteSaved);
        final reconciledFiles = forceCloud ? remoteFiles : max(_totalFilesSlimmed, remoteFiles);

        final changedRemotely = !forceCloud && (reconciledBytes > remoteBytes ||
            reconciledSaved > remoteSaved ||
            reconciledFiles > remoteFiles);

        _accountBytesSlimmed = reconciledBytes;
        _totalBytesSaved = reconciledSaved;
        _totalFilesSlimmed = reconciledFiles;
        _quotaLimitBytes = remoteQuota;

        await _keychain.setBytesSlimmed(_accountBytesSlimmed);
        await _keychain.setBytesSaved(_totalBytesSaved);
        await _keychain.setFilesSlimmed(_totalFilesSlimmed);
        await _keychain.setQuotaLimitBytes(_quotaLimitBytes);
        await _saveLocalCache();

        // Check 1-device seat allocation limit
        final rawDevices = fields['active_devices']?['arrayValue']?['values'] as List<dynamic>?;
        _activeSeats = rawDevices != null
            ? rawDevices.map((v) => v['stringValue']?.toString() ?? '').where((s) => s.isNotEmpty).toList()
            : <String>[];
        _maxSeats = 1;
        _accountInvoiceId = fields['invoice_id']?['stringValue'];

        final isDeviceRegistered = clientId.isNotEmpty && _activeSeats.contains(clientId);
        _isSeatLimitReached = !isDeviceRegistered && _activeSeats.isNotEmpty;

        // Manage commercial license strictly from Google account
        if (hasValidPlan) {
          _activePlanId = fields['plan_id']?['stringValue']?.toString();
          _activePlanName = fields['plan_name']?['stringValue']?.toString();
          if (!_isSeatLimitReached) {
            final internalLicenseId = fields['internal_license_id']?['stringValue'] ?? 'GOOGLE-$emailDocId';
            await activateLicense(
              licenseKey: internalLicenseId,
              validityDays: validityDays,
              quotaBytes: _quotaLimitBytes,
              expiresAt: resolvedExpiresAt,
              planId: _activePlanId,
              planName: _activePlanName,
            );
          } else {
            _isLicenseActivated = false;
            _licenseExpiresAt = resolvedExpiresAt;
            await _keychain.setLicenseActivated(false);
          }
        } else {
          // Trial or expired Google account
          _isLicenseActivated = false;
          _licenseKey = null;
          _licenseExpiresAt = resolvedExpiresAt;
          _activePlanId = null;
          _activePlanName = null;
          _quotaLimitBytes = _trialLimitBytes;
          await _keychain.setLicenseActivated(false);
          await _saveLocalCache();
        }

        if (changedRemotely || (remoteBytes == 0 && _accountBytesSlimmed > 0)) {
          await _patchUserQuotaToFirestore(client, emailDocId);
        }
        notifyListeners();
      } else if (resp.statusCode == 404) {
        // Brand new Google user: starts with 0 account bytes (PC 5 GB trial cap still applies)
        _isLicenseActivated = false;
        _licenseKey = null;
        _licenseExpiresAt = null;
        _activePlanId = null;
        _activePlanName = null;
        _accountBytesSlimmed = 0;
        _trialLimitBytes = _globalTrialLimitBytes;
        _quotaLimitBytes = _trialLimitBytes;
        await _keychain.setLicenseActivated(false);
        await _keychain.setBytesSlimmed(0);
        await _keychain.setQuotaLimitBytes(_trialLimitBytes);
        await _saveLocalCache();
        await _patchUserQuotaToFirestore(client, emailDocId);
        notifyListeners();
      }
      client.close();
    } catch (e) {
      debugPrint('Sync with Google account error: $e');
    }
  }

  Future<void> _patchUserQuotaToFirestore(HttpClient client, String emailDocId) async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final acctTbSlimmed = _accountBytesSlimmed / 1099511627776.0;
    final payload = {
      'fields': {
        'bytes_slimmed': {'integerValue': _accountBytesSlimmed.toString()},
        'tb_slimmed': {'doubleValue': double.parse(acctTbSlimmed.toStringAsFixed(4))},
        'bytes_saved': {'integerValue': _totalBytesSaved.toString()},
        'files_count': {'integerValue': _totalFilesSlimmed.toString()},
        'quota_limit_bytes': {'integerValue': _quotaLimitBytes.toString()},
        'quota_limit_tb': {'doubleValue': double.parse(quotaLimitTb.toStringAsFixed(1))},
        'last_slimmed_at': {'stringValue': _lastSlimmedAt?.toIso8601String() ?? nowIso},
      }
    };

    const fieldsQuery = 'updateMask.fieldPaths=bytes_slimmed'
        '&updateMask.fieldPaths=tb_slimmed'
        '&updateMask.fieldPaths=bytes_saved'
        '&updateMask.fieldPaths=files_count'
        '&updateMask.fieldPaths=quota_limit_bytes'
        '&updateMask.fieldPaths=quota_limit_tb'
        '&updateMask.fieldPaths=last_slimmed_at';

    final uri = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/user_$emailDocId?$fieldsQuery&key=$apiKey',
    );
    final req = await client.patchUrl(uri);
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(payload));
    final resp = await req.close();
    await resp.drain();
  }
}
