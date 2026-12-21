import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../services/activation_service.dart';
import '../services/auth_service.dart';
import '../services/quota_service.dart';
import 'terms_dialog.dart';

class UpiPaymentDialog extends StatefulWidget {
  final bool isTrialExpired;

  const UpiPaymentDialog({
    super.key,
    this.isTrialExpired = false,
  });

  @override
  State<UpiPaymentDialog> createState() => _UpiPaymentDialogState();
}

class _UpiPaymentDialogState extends State<UpiPaymentDialog> {
  final QuotaService _quotaService = QuotaService();
  final ActivationService _activationService = ActivationService();

  Timer? _pollingTimer;
  bool _isChecking = false;
  bool _isActivated = false;
  bool _isLoadingPlans = false;
  String? _statusFeedback;
  String? _activatedPlanSummary;

  int _selectedPlanIndex = 0;

  // Coupon verification state (verified against Firestore coupon_<CODE>)
  String _verifiedCouponCode = '';
  String? _verifiedTargetPlanId;
  int _verifiedCouponDiscount = 0;
  final Map<String, int> _couponPlanPrices = {};
  bool _isCouponApplied = false;
  bool _isVerifyingCoupon = false;
  bool _isInstallmentMode = false; // false = Full (100%), true = 2 Installments (60% / 40%)
  bool _startedInPartialMode = false;
  String? _couponFeedback;
  final TextEditingController _couponController = TextEditingController();

  bool get _isPartialBalanceMode => _quotaService.isPartialPaid;

  StudioPlan? get _partialTargetPlan {
    final pid = _quotaService.activePlanId;
    if (pid != null && pid.isNotEmpty) {
      for (final p in _plans) {
        if (p.id == pid) return p;
      }
    }
    return _selectedPlan;
  }

  bool get _isPartialOfferRate {
    final p = _partialTargetPlan;
    final total = _quotaService.totalPlanAmount;
    if (p == null || total <= 0) return false;
    return total < p.amount;
  }

  String get _clientId => _activationService.currentActivation?.clientId ?? '';

  List<StudioPlan> get _plans => _quotaService.plans;

  StudioPlan? get _selectedPlan {
    final list = _plans;
    if (list.isEmpty) return null;
    final idx = _selectedPlanIndex.clamp(0, list.length - 1);
    return list[idx];
  }

  bool _couponAppliesTo(StudioPlan plan) {
    if (!_isCouponApplied) return false;
    final locked = _verifiedTargetPlanId;
    if (locked != null && locked.isNotEmpty) {
      return locked == plan.id;
    }
    return true;
  }

  int _fullPlanAmountFor(StudioPlan plan) {
    if (_couponAppliesTo(plan)) {
      final overridePrice = _couponPlanPrices[plan.id];
      if (overridePrice != null && overridePrice > 0) {
        return overridePrice;
      }
      if (plan.discountedAmount > 0 && plan.discountedAmount < plan.amount) {
        return plan.discountedAmount;
      }
      if (_verifiedCouponDiscount > 0) {
        return max(1, plan.amount - _verifiedCouponDiscount);
      }
    }
    return plan.amount;
  }

  int _currentAmountFor(StudioPlan plan) {
    if (_isPartialBalanceMode) {
      return _quotaService.remainingDue;
    }
    if (_isInstallmentMode && _quotaService.installmentEnabled) {
      final useOffer = _couponAppliesTo(plan);
      if (useOffer) {
        return plan.discountedInstallment1Amount > 0
            ? plan.discountedInstallment1Amount
            : (_fullPlanAmountFor(plan) * 0.6).round();
      }
      return plan.installment1Amount > 0
          ? plan.installment1Amount
          : (plan.amount * 0.6).round();
    }
    return _fullPlanAmountFor(plan);
  }

  int _balanceDueFor(StudioPlan plan) {
    if (_isPartialBalanceMode) return _quotaService.remainingDue;
    if (!_isInstallmentMode || !_quotaService.installmentEnabled) return 0;
    final useOffer = _couponAppliesTo(plan);
    if (useOffer) {
      return plan.discountedInstallment2Amount > 0
          ? plan.discountedInstallment2Amount
          : max(0, _fullPlanAmountFor(plan) - _currentAmountFor(plan));
    }
    return plan.installment2Amount > 0
        ? plan.installment2Amount
        : max(0, plan.amount - _currentAmountFor(plan));
  }

  // Full amount is shown until a valid coupon is applied (no strikethrough cut amounts).

  String _formatAmount(int numVal) {
    return numVal.toString().replaceAllMapped(
      RegExp(r'(\d+?)(?=(\d\d)+(\d)(?!\d))'),
      (Match m) => '${m[1]},',
    );
  }

  String _formatTb(double tb) =>
      tb == tb.roundToDouble() ? tb.toStringAsFixed(0) : tb.toStringAsFixed(1);

  static const String _lockedCheckoutBaseUrl = 'https://neertechtechnologies.in/checkout';

  String _currentPaymentUrlFor(StudioPlan plan) {
    final user = AuthService().currentUser;
    final String installmentTag;
    final bool includeCoupon;
    final String paymentModeKey;

    if (_isPartialBalanceMode) {
      installmentTag = '2';
      includeCoupon = false;
      paymentModeKey = 'installment_2';
    } else if (_isInstallmentMode && _quotaService.installmentEnabled) {
      installmentTag = '1';
      includeCoupon = _couponAppliesTo(plan);
      paymentModeKey = 'installment';
    } else {
      installmentTag = '0';
      includeCoupon = _couponAppliesTo(plan);
      paymentModeKey = 'full';
    }

    // Primary path: Server-created locked-amount Cashfree PG Order via hosted checkout launcher
    if (user != null && user.email.isNotEmpty) {
      final params = <String>[
        'email=${Uri.encodeComponent(user.email)}',
        'plan=${Uri.encodeComponent(plan.id)}',
        'mode=$paymentModeKey',
      ];
      if (includeCoupon && _verifiedCouponCode.isNotEmpty) {
        params.add('coupon=${Uri.encodeComponent(_verifiedCouponCode)}');
      }
      if (_isPartialBalanceMode && _isPartialOfferRate) {
        params.add('offer=1');
      }
      if (_clientId.isNotEmpty) {
        params.add('client_id=${Uri.encodeComponent(_clientId)}');
      }
      return '$_lockedCheckoutBaseUrl?${params.join('&')}';
    }

    // Fallback when user email is unavailable: direct Cashfree Payment Form
    final String baseUrl;
    if (_isPartialBalanceMode) {
      baseUrl = _isPartialOfferRate
          ? (plan.cashfreeOfferPartUrl.isNotEmpty
              ? plan.cashfreeOfferPartUrl
              : _quotaService.cashfreeOfferPartUrl)
          : (plan.cashfreePartUrl.isNotEmpty
              ? plan.cashfreePartUrl
              : _quotaService.cashfreePartUrl);
    } else if (_isInstallmentMode && _quotaService.installmentEnabled) {
      baseUrl = includeCoupon
          ? (plan.cashfreeOfferPartUrl.isNotEmpty
              ? plan.cashfreeOfferPartUrl
              : _quotaService.cashfreeOfferPartUrl)
          : (plan.cashfreePartUrl.isNotEmpty
              ? plan.cashfreePartUrl
              : _quotaService.cashfreePartUrl);
    } else {
      baseUrl = includeCoupon
          ? (plan.cashfreeOfferUrl.isNotEmpty
              ? plan.cashfreeOfferUrl
              : _quotaService.cashfreeOfferUrl)
          : (plan.cashfreeUrl.isNotEmpty
              ? plan.cashfreeUrl
              : _quotaService.cashfreePaymentUrl);
    }

    final separator = baseUrl.contains('?') ? '&' : '?';
    final queryParams = <String>[];
    if (_clientId.isNotEmpty) {
      queryParams.add('customer_id=${Uri.encodeComponent(_clientId)}');
    }
    queryParams.add('plan=${Uri.encodeComponent(plan.id)}');
    queryParams.add('amount=${_currentAmountFor(plan)}');
    queryParams.add('installment=$installmentTag');
    if (includeCoupon && _verifiedCouponCode.isNotEmpty) {
      queryParams.add('coupon=${Uri.encodeComponent(_verifiedCouponCode)}');
    }
    return '$baseUrl$separator${queryParams.join('&')}';
  }

  Future<void> _recordPendingCouponForUser(String couponCode) async {
    final user = AuthService().currentUser;
    if (user == null || user.email.isEmpty) return;
    try {
      final emailDocId = AuthService.emailToDocId(user.email);
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 5);
      final uri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/${QuotaService.projectId}/databases/(default)/documents/apps/${QuotaService.appId}/clients/user_$emailDocId'
        '?updateMask.fieldPaths=pending_coupon&updateMask.fieldPaths=pending_coupon_at&key=${QuotaService.apiKey}',
      );
      final req = await client.patchUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'fields': {
          'pending_coupon': {'stringValue': couponCode},
          'pending_coupon_at': {'stringValue': DateTime.now().toUtc().toIso8601String()},
        },
      }));
      final resp = await req.close();
      await resp.drain();
      client.close();
    } catch (_) {}
  }

  Future<void> _validateAndApplyCoupon(String code) async {
    final cleanCode = code.trim().toUpperCase();
    if (cleanCode.isEmpty) {
      setState(() {
        _isCouponApplied = false;
        _verifiedCouponCode = '';
        _verifiedTargetPlanId = null;
        _verifiedCouponDiscount = 0;
        _couponPlanPrices.clear();
        _couponFeedback = null;
      });
      return;
    }

    setState(() {
      _isVerifyingCoupon = true;
      _couponFeedback = 'Verifying coupon with server...';
    });

    String failureMsg = '❌ Invalid or expired coupon code. Standard pricing applies.';

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 6);
      final uri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/${QuotaService.projectId}/databases/(default)/documents/apps/${QuotaService.appId}/clients/coupon_$cleanCode?key=${QuotaService.apiKey}',
      );
      final req = await client.getUrl(uri);
      final resp = await req.close();
      if (resp.statusCode == 200) {
        final body = await utf8.decoder.bind(resp).join();
        final doc = jsonDecode(body) as Map<String, dynamic>;
        final fields = doc['fields'] as Map<String, dynamic>? ?? {};
        final isActive = fields['is_active']?['booleanValue'] == true;
        final isUsed = fields['is_used']?['booleanValue'] == true;
        final oneTime = fields['one_time']?['booleanValue'] == true;
        final maxUses = _parseFirestoreInt(fields['max_uses']) ?? (oneTime ? 1 : 0);
        final usedCount = _parseFirestoreInt(fields['used_count']) ?? 0;

        final expiresAtStr = fields['expires_at']?['stringValue']?.toString();
        final expiresAt = expiresAtStr != null ? DateTime.tryParse(expiresAtStr) : null;
        final notExpired = expiresAt == null || DateTime.now().isBefore(expiresAt);

        if (isUsed || (maxUses > 0 && usedCount >= maxUses)) {
          failureMsg = '❌ This one-time coupon ($cleanCode) has already been used.';
        } else if (!notExpired) {
          failureMsg = '❌ Coupon $cleanCode has expired.';
        } else if (isActive) {
          final parsedDiscount = _parseFirestoreInt(fields['discount_amount']) ?? _quotaService.couponDiscount;
          final targetPlanId = fields['target_plan_id']?['stringValue']?.toString().trim();
          final targetPlanName = fields['target_plan_name']?['stringValue']?.toString().trim();
          final Map<String, int> perPlanOverrides = {};
          for (final plan in _plans) {
            final byPlanKey = _parseFirestoreInt(fields['${plan.id}_price']) ??
                _parseFirestoreInt(fields['plan_${plan.id}_price']);
            if (byPlanKey != null && byPlanKey > 0) {
              perPlanOverrides[plan.id] = byPlanKey;
            }
          }

          int? switchIdx;
          if (targetPlanId != null && targetPlanId.isNotEmpty) {
            final idx = _plans.indexWhere((p) => p.id == targetPlanId);
            if (idx >= 0) switchIdx = idx;
          }

          if (mounted) {
            setState(() {
              _isCouponApplied = true;
              _verifiedCouponCode = cleanCode;
              _verifiedTargetPlanId = (targetPlanId != null && targetPlanId.isNotEmpty) ? targetPlanId : null;
              _verifiedCouponDiscount = parsedDiscount;
              if (switchIdx != null) {
                _selectedPlanIndex = switchIdx;
              }
              _couponPlanPrices
                ..clear()
                ..addAll(perPlanOverrides);
              _isVerifyingCoupon = false;
              final planNote = (targetPlanName != null && targetPlanName.isNotEmpty)
                  ? ' for $targetPlanName'
                  : '';
              _couponFeedback = '🎉 ${oneTime ? "One-time coupon" : "Coupon"} $cleanCode applied$planNote! Checkout will redirect to Offer Page.';
            });
          }
          _recordPendingCouponForUser(cleanCode);
          client.close();
          return;
        }
      }
      client.close();
    } catch (_) {}

    if (mounted) {
      setState(() {
        _isCouponApplied = false;
        _verifiedCouponCode = '';
        _verifiedTargetPlanId = null;
        _verifiedCouponDiscount = 0;
        _couponPlanPrices.clear();
        _isVerifyingCoupon = false;
        _couponFeedback = failureMsg;
      });
    }
  }

  int? _parseFirestoreInt(dynamic field) {
    if (field == null || field is! Map) return null;
    if (field.containsKey('integerValue')) {
      return int.tryParse(field['integerValue'].toString());
    }
    if (field.containsKey('doubleValue')) {
      final d = double.tryParse(field['doubleValue'].toString());
      return d?.round();
    }
    if (field.containsKey('stringValue')) {
      return int.tryParse(field['stringValue'].toString());
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _startedInPartialMode = _quotaService.isPartialPaid;
    _loadDynamicPricingConfig();

    // Poll strictly the logged-in Google account doc every 3 seconds
    _pollingTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!_isActivated && !_isChecking) {
        _checkPaymentAndAutoActivate(isBackground: true);
      }
    });
  }

  /// Fetches live commercial plans & Cashfree links dynamically from Firestore `global_pricing`
  Future<void> _loadDynamicPricingConfig() async {
    if (mounted) {
      setState(() => _isLoadingPlans = _plans.isEmpty);
    }
    await _quotaService.fetchGlobalPricingPolicy();
    if (mounted) {
      setState(() {
        _isLoadingPlans = false;
        if (_plans.isNotEmpty) {
          _selectedPlanIndex = _selectedPlanIndex.clamp(0, _plans.length - 1);
        }
      });
    }
  }

  @override
  void dispose() {
    _pollingTimer?.cancel();
    _couponController.dispose();
    super.dispose();
  }

  /// Checks payment status strictly on the logged-in Google Account document in Firestore.
  /// Activation happens server-side via the Cashfree webhook; client never self-writes PAID flags.
  Future<void> _checkPaymentAndAutoActivate({bool isBackground = false}) async {
    if (_isActivated) return;

    final currentUser = AuthService().currentUser;
    if (currentUser == null || currentUser.email.isEmpty) {
      if (!isBackground && mounted) {
        setState(() {
          _isChecking = false;
          _statusFeedback = 'Please sign in with Google first to link your payment.';
        });
      }
      return;
    }

    if (!isBackground) {
      setState(() {
        _isChecking = true;
        _statusFeedback = 'Checking payment status for ${currentUser.email}...';
      });
    }

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 6);

      final emailDocId = AuthService.emailToDocId(currentUser.email);
      final userUri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/${QuotaService.projectId}/databases/(default)/documents/apps/${QuotaService.appId}/clients/user_$emailDocId?key=${QuotaService.apiKey}',
      );
      final userReq = await client.getUrl(userUri);
      final userResp = await userReq.close();
      final userBody = await utf8.decoder.bind(userResp).join();
      client.close();

      bool hasValidPlan = false;
      String? remotePlanName;
      double? remoteQuotaTb;

      if (userResp.statusCode == 200) {
        final userDoc = jsonDecode(userBody) as Map<String, dynamic>;
        final userFields = userDoc['fields'] as Map<String, dynamic>? ?? {};

        final isUserActivated = userFields['is_license_activated']?['booleanValue'] == true;
        final userPayStatus = (userFields['payment_status']?['stringValue'] ?? '').toUpperCase();
        final hasPaidFlag = _startedInPartialMode
            ? (userPayStatus == 'PAID' || userPayStatus == 'SUCCESS')
            : (isUserActivated || userPayStatus == 'PAID' || userPayStatus == 'SUCCESS');

        final validityDays = _parseFirestoreInt(userFields['validity_days']) ?? 365;
        final expiresAtStr = userFields['expires_at']?['stringValue']?.toString() ??
            userFields['license_expires_at']?['stringValue']?.toString();
        final activatedAtStr = userFields['activated_at']?['stringValue']?.toString();

        DateTime? resolvedExpiresAt = expiresAtStr != null ? DateTime.tryParse(expiresAtStr) : null;
        if (resolvedExpiresAt == null && activatedAtStr != null) {
          final actAt = DateTime.tryParse(activatedAtStr);
          if (actAt != null) {
            resolvedExpiresAt = actAt.add(Duration(days: validityDays));
          }
        }
        final isNotExpired = resolvedExpiresAt == null || DateTime.now().isBefore(resolvedExpiresAt);

        if (hasPaidFlag && isNotExpired) {
          hasValidPlan = true;
          remotePlanName = userFields['plan_name']?['stringValue']?.toString();
          final quotaBytes = _parseFirestoreInt(userFields['quota_limit_bytes']) ?? QuotaService.defaultQuotaBytes;
          remoteQuotaTb = quotaBytes / 1099511627776.0;
        }
      }

      if (hasValidPlan) {
        _pollingTimer?.cancel();

        await _quotaService.syncWithGoogleAccount(
          user: currentUser,
          clientId: _clientId,
          refreshGlobalPolicy: false,
        );

        if (_quotaService.isSeatLimitReached) {
          if (mounted) {
            setState(() {
              _isChecking = false;
              _statusFeedback =
                  'Payment verified for ${currentUser.email}, but your account is active on another PC. Close and transfer your seat from Account settings.';
            });
          }
          return;
        }

        final quotaDisplay = remoteQuotaTb != null ? '${_formatTb(remoteQuotaTb)} TB' : '${_formatTb(_quotaService.quotaLimitTb)} TB';
        final planDisplay = (remotePlanName != null && remotePlanName.isNotEmpty)
            ? remotePlanName
            : '$quotaDisplay Studio';

        if (mounted) {
          setState(() {
            _isActivated = true;
            _isChecking = false;
            _activatedPlanSummary = planDisplay;
            _statusFeedback = '🎉 Payment Confirmed! $planDisplay is now ACTIVE on ${currentUser.email}.';
          });
        }

        await Future.delayed(const Duration(milliseconds: 1800));
        if (mounted) {
          Navigator.of(context).pop(true);
        }
        return;
      }

      if (!isBackground && mounted) {
        setState(() {
          _isChecking = false;
          _statusFeedback = _startedInPartialMode
              ? '40% balance payment not detected yet for ${currentUser.email}. Complete Cashfree checkout to unlock your full plan.'
              : 'Payment not detected yet for ${currentUser.email}. Make sure you use the same Google email at Cashfree checkout.';
        });
      }
    } catch (_) {
      if (!isBackground && mounted) {
        setState(() {
          _isChecking = false;
          _statusFeedback = 'Connection check failed. Please check internet connection.';
        });
      }
    }
  }

  void _openCashfreeCheckout(StudioPlan plan) {
    if (_couponAppliesTo(plan) && _verifiedCouponCode.isNotEmpty) {
      _recordPendingCouponForUser(_verifiedCouponCode);
    }
    final targetUrl = _currentPaymentUrlFor(plan);

    Clipboard.setData(ClipboardData(text: targetUrl));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Opening secure Cashfree checkout in your browser...'),
        backgroundColor: Color(0xFF00E5FF),
        duration: Duration(seconds: 3),
      ),
    );
    try {
      if (!kIsWeb && Platform.isWindows) {
        final safeUrl = targetUrl.replaceAll("'", "''");
        Process.run('powershell', ['-NoProfile', '-Command', "Start-Process '$safeUrl'"]);
      } else if (!kIsWeb && Platform.isMacOS) {
        Process.run('open', [targetUrl]);
      } else if (!kIsWeb && Platform.isLinux) {
        Process.run('xdg-open', [targetUrl]);
      }
    } catch (_) {}
  }

  Widget _buildPlanCard(StudioPlan plan, int index, {bool expanded = true}) {
    final isSelected = _selectedPlan?.id == plan.id;
    final activeAmt = _currentAmountFor(plan);

    final card = InkWell(
      onTap: () {
        if (_selectedPlanIndex != index) {
          setState(() => _selectedPlanIndex = index);
        }
      },
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFF00E5FF).withValues(alpha: 0.16) : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected ? const Color(0xFF00E5FF) : Colors.white.withValues(alpha: 0.06),
            width: 1.2,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    plan.name,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isSelected ? Colors.white : Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (plan.badge.isNotEmpty) ...[
                  const SizedBox(width: 5),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFD700).withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: const Color(0xFFFFD700), width: 0.8),
                    ),
                    child: Text(
                      plan.badge,
                      style: const TextStyle(
                        color: Color(0xFFFFD700),
                        fontSize: 7.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 2),
            Text(
              '${_formatTb(plan.quotaTb)} TB • ${plan.validityLabel}',
              style: const TextStyle(color: Colors.white54, fontSize: 10),
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '₹${_formatAmount(activeAmt)}',
                  style: TextStyle(
                    color: isSelected ? const Color(0xFF00E676) : Colors.white70,
                    fontSize: 13.5,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    return expanded ? Expanded(child: card) : SizedBox(width: 190, child: card);
  }

  @override
  Widget build(BuildContext context) {
    final userEmail = AuthService().currentUser?.email;
    final selectedPlan = _selectedPlan;
    final plans = _plans;

    return Dialog(
      backgroundColor: const Color(0xFF0F141C),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: _isActivated ? const Color(0xFF25D366) : const Color(0xFF00E5FF),
          width: 1.4,
        ),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 700),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Top Header
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: (_isActivated ? const Color(0xFF25D366) : const Color(0xFF00E5FF))
                          .withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      _isActivated ? Icons.check_circle_rounded : Icons.lock_outline_rounded,
                      color: _isActivated ? const Color(0xFF25D366) : const Color(0xFF00E5FF),
                      size: 28,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _isActivated
                              ? 'Plan Activated Successfully!'
                              : (widget.isTrialExpired
                                  ? '${_quotaService.trialLimitGb.toStringAsFixed(0)} GB Free Trial Finished'
                                  : 'NeerTech Slim4K Studio Cloud Plans'),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _isActivated
                              ? 'Your ${_activatedPlanSummary ?? 'Studio'} plan is now linked to ${userEmail ?? 'your Google account'}.'
                              : 'Pay Online via Cashfree — Auto-Activates Directly on Your Google Account',
                          style: const TextStyle(color: Colors.white60, fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, color: Colors.white54),
                  ),
                ],
              ),

              const SizedBox(height: 18),
              const Divider(color: Color(0xFF21262D), height: 1),
              const SizedBox(height: 18),

              // Dynamic Plan Selector loaded from Firestore
              if (!_isActivated) ...[
                if (_isLoadingPlans && plans.isEmpty)
                  Container(
                    margin: const EdgeInsets.only(bottom: 16),
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: const Color(0xFF161B22),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF00E5FF)),
                        ),
                        SizedBox(width: 10),
                        Text(
                          'Loading live Studio plans from Firestore...',
                          style: TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                      ],
                    ),
                  )
                else if (plans.isEmpty)
                  Container(
                    margin: const EdgeInsets.only(bottom: 16),
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFF161B22),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.orangeAccent.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.cloud_off_rounded, color: Colors.orangeAccent, size: 20),
                        const SizedBox(width: 10),
                        const Expanded(
                          child: Text(
                            'Could not load live plans from cloud. Check internet connection and retry.',
                            style: TextStyle(color: Colors.white70, fontSize: 11.5),
                          ),
                        ),
                        TextButton(
                          onPressed: _loadDynamicPricingConfig,
                          child: const Text('Retry', style: TextStyle(color: Color(0xFF00E5FF))),
                        ),
                      ],
                    ),
                  )
                else
                  if (_isPartialBalanceMode)
                    Container(
                      margin: const EdgeInsets.only(bottom: 14),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFB300).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFFFB300), width: 1.3),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '2ND INSTALLMENT (40% BALANCE DUE)',
                            style: TextStyle(
                              color: Color(0xFFFFD54F),
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                              letterSpacing: 0.6,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'Plan: ${_quotaService.activePlanName ?? selectedPlan?.name ?? 'Studio Plan'} • Remaining Balance: ₹${_formatAmount(_quotaService.remainingDue)}',
                            style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Clearing this 40% balance unlocks the full ${_formatTb(_quotaService.fullPlanQuotaTb > 0 ? _quotaService.fullPlanQuotaTb : (selectedPlan?.quotaTb ?? 12))} TB quota & full validity automatically.',
                            style: const TextStyle(color: Colors.white70, fontSize: 11),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: const Color(0xFF161B22),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                      ),
                      child: plans.length <= 3
                          ? Row(
                              children: [
                                for (var i = 0; i < plans.length; i++) ...[
                                  if (i > 0) const SizedBox(width: 6),
                                  _buildPlanCard(plans[i], i, expanded: true),
                                ],
                              ],
                            )
                          : Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (var i = 0; i < plans.length; i++)
                                  _buildPlanCard(plans[i], i, expanded: false),
                              ],
                            ),
                    ),
                    if (_quotaService.installmentEnabled)
                      Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: const Color(0xFF161B22),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: InkWell(
                                onTap: () => setState(() => _isInstallmentMode = false),
                                borderRadius: BorderRadius.circular(8),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  decoration: BoxDecoration(
                                    color: !_isInstallmentMode
                                        ? const Color(0xFF00E5FF).withValues(alpha: 0.16)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: !_isInstallmentMode ? const Color(0xFF00E5FF) : Colors.transparent,
                                    ),
                                  ),
                                  child: const Column(
                                    children: [
                                      Text('Full Payment (100%)', style: TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.bold)),
                                      Text('Unlock full TB instantly', style: TextStyle(color: Colors.white54, fontSize: 9.5)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: InkWell(
                                onTap: () => setState(() => _isInstallmentMode = true),
                                borderRadius: BorderRadius.circular(8),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  decoration: BoxDecoration(
                                    color: _isInstallmentMode
                                        ? const Color(0xFFFFB300).withValues(alpha: 0.18)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: _isInstallmentMode ? const Color(0xFFFFB300) : Colors.transparent,
                                    ),
                                  ),
                                  child: const Column(
                                    children: [
                                      Text('2 Installments (60/40)', style: TextStyle(color: Color(0xFFFFD54F), fontSize: 11.5, fontWeight: FontWeight.bold)),
                                      Text('1 TB / 30 days • 40% later', style: TextStyle(color: Colors.white60, fontSize: 9.5)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],

                // Coupon Code Input (hidden when completing a 2nd installment balance)
                if (!_isPartialBalanceMode)
                  Container(
                  margin: const EdgeInsets.only(bottom: 16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF161B22),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: _isCouponApplied
                          ? const Color(0xFF00E676).withValues(alpha: 0.5)
                          : const Color(0xFF00E5FF).withValues(alpha: 0.25),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.local_offer_outlined, color: Color(0xFF00E5FF), size: 15),
                          const SizedBox(width: 6),
                          const Expanded(
                            child: Text(
                              'HAVE A PROMO / SALES AGENT COUPON?',
                              style: TextStyle(
                                color: Color(0xFF00E5FF),
                                fontSize: 10.5,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 0.5,
                              ),
                            ),
                          ),
                          if (_isCouponApplied)
                            InkWell(
                              onTap: () {
                                _couponController.clear();
                                _validateAndApplyCoupon('');
                              },
                              child: const Text(
                                'Remove',
                                style: TextStyle(color: Colors.white54, fontSize: 10.5, decoration: TextDecoration.underline),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 34,
                              child: TextField(
                                controller: _couponController,
                                textCapitalization: TextCapitalization.characters,
                                style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                                decoration: InputDecoration(
                                  hintText: 'Enter offer coupon code',
                                  hintStyle: TextStyle(color: Colors.white.withValues(alpha: 0.3), fontSize: 11),
                                  filled: true,
                                  fillColor: const Color(0xFF0D1117),
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(6),
                                    borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.15)),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(6),
                                    borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.15)),
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(6),
                                    borderSide: const BorderSide(color: Color(0xFF00E5FF)),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(
                            height: 34,
                            child: ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF21262D),
                                foregroundColor: Colors.white,
                                side: BorderSide(color: Colors.white.withValues(alpha: 0.2)),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                              ),
                              onPressed: _isVerifyingCoupon
                                  ? null
                                  : () => _validateAndApplyCoupon(_couponController.text),
                              child: _isVerifyingCoupon
                                  ? const SizedBox(
                                      width: 12,
                                      height: 12,
                                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                    )
                                  : const Text('Apply', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                            ),
                          ),
                        ],
                      ),
                      if (_couponFeedback != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          _couponFeedback!,
                          style: TextStyle(
                            color: _isCouponApplied ? const Color(0xFF00E676) : const Color(0xFFFF5252),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],

              // Two Column Body: Left = Cashfree QR Code, Right = Actions & Google Account Auto-Activation
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // LEFT: CASHFREE QR CODE & PRICING
                  if (selectedPlan != null)
                    Expanded(
                      flex: 5,
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF161B22),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                        ),
                        child: Column(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: const Color(0xFF00E5FF).withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.shield_outlined, color: Color(0xFF00E5FF), size: 14),
                                  SizedBox(width: 4),
                                  Text(
                                    'CASHFREE SECURE CHECKOUT',
                                    style: TextStyle(
                                      color: Color(0xFF00E5FF),
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 12),

                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: QrImageView(
                                data: _currentPaymentUrlFor(selectedPlan),
                                version: QrVersions.auto,
                                size: 185.0,
                                backgroundColor: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 12),

                            Builder(
                              builder: (context) {
                                final activeAmt = _currentAmountFor(selectedPlan);
                                final couponActiveHere = !_isPartialBalanceMode && _couponAppliesTo(selectedPlan);
                                final savings = couponActiveHere && selectedPlan.amount > _fullPlanAmountFor(selectedPlan)
                                    ? selectedPlan.amount - _fullPlanAmountFor(selectedPlan)
                                    : 0;
                                final suffixLabel = _isPartialBalanceMode
                                    ? '40% Balance'
                                    : (_isInstallmentMode && _quotaService.installmentEnabled
                                        ? '60% Down'
                                        : '/ ${selectedPlan.validityLabel}');
                                final badgeLabel = _isPartialBalanceMode
                                    ? 'UNLOCKS FULL ${_formatTb(_quotaService.fullPlanQuotaTb > 0 ? _quotaService.fullPlanQuotaTb : selectedPlan.quotaTb)} TB'
                                    : (_isInstallmentMode && _quotaService.installmentEnabled
                                        ? '1 TB / ${_quotaService.installmentDueDays}D • ₹${_formatAmount(_balanceDueFor(selectedPlan))} LATER${couponActiveHere && savings > 0 ? ' • ₹${_formatAmount(savings)} OFF' : ''}'
                                        : (couponActiveHere && savings > 0
                                            ? '🎉 ₹${_formatAmount(savings)} COUPON APPLIED'
                                            : (selectedPlan.badge.isNotEmpty
                                                ? '${selectedPlan.badge} • ${selectedPlan.validityLabel.toUpperCase()}'
                                                : selectedPlan.validityLabel.toUpperCase())));
                                return Column(
                                  children: [
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment: CrossAxisAlignment.baseline,
                                      textBaseline: TextBaseline.alphabetic,
                                      children: [
                                        Text(
                                          '₹${_formatAmount(activeAmt)}',
                                          style: const TextStyle(
                                            color: Color(0xFF00E676),
                                            fontSize: 22,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          suffixLabel,
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF00E676).withValues(alpha: 0.15),
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: const Color(0xFF00E676).withValues(alpha: 0.3),
                                        ),
                                      ),
                                      child: Text(
                                        badgeLabel,
                                        style: const TextStyle(
                                          color: Color(0xFF00E676),
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.bold,
                                          letterSpacing: 0.5,
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '${_formatTb(selectedPlan.quotaTb)} TB 4K Video Slimming Quota',
                              style: const TextStyle(color: Colors.white54, fontSize: 10.5),
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'Scan with phone camera to open Cashfree on mobile',
                              style: TextStyle(color: Colors.white70, fontSize: 10),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              'UPI • Cards • NetBanking • Wallets',
                              style: TextStyle(color: Colors.white38, fontSize: 9),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    ),

                  if (selectedPlan != null) const SizedBox(width: 18),

                  // RIGHT: CASHFREE ACTION & GOOGLE ACCOUNT AUTO-ACTIVATION FLOW
                  Expanded(
                    flex: 6,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Live Auto-Listening Status Box
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: _isActivated
                                ? const Color(0xFF25D366).withValues(alpha: 0.12)
                                : const Color(0xFF00E5FF).withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: _isActivated
                                  ? const Color(0xFF25D366).withValues(alpha: 0.4)
                                  : const Color(0xFF00E5FF).withValues(alpha: 0.3),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  if (_isActivated)
                                    const Icon(Icons.check_circle, color: Color(0xFF25D366), size: 18)
                                  else
                                    const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Color(0xFF00E5FF),
                                      ),
                                    ),
                                  const SizedBox(width: 8),
                                  Text(
                                    _isActivated ? 'PLAN ACTIVE' : 'GOOGLE ACCOUNT AUTO-ACTIVATION',
                                    style: TextStyle(
                                      color: _isActivated ? const Color(0xFF25D366) : const Color(0xFF00E5FF),
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.bold,
                                      letterSpacing: 0.7,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _isActivated
                                    ? 'Payment confirmed! ${_activatedPlanSummary ?? 'Your plan'} is now active on ${userEmail ?? 'your Google account'}.'
                                    : (userEmail != null && userEmail.isNotEmpty
                                        ? 'Complete payment on Cashfree using $userEmail. Your plan activates directly on this Google account — no license key needed!'
                                        : 'Please sign in with Google first, then pay with the same Google email to activate your plan automatically.'),
                                style: const TextStyle(color: Colors.white70, fontSize: 11.5, height: 1.4),
                              ),
                            ],
                          ),
                        ),

                        if (_statusFeedback != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            _statusFeedback!,
                            style: TextStyle(
                              color: _isActivated ? const Color(0xFF25D366) : const Color(0xFF00E5FF),
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],

                        const SizedBox(height: 16),

                        // Exact Cashfree Amount Instruction + PRIMARY BUTTON
                        if (!_isActivated && selectedPlan != null) ...[
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: (_isPartialBalanceMode || _isInstallmentMode)
                                  ? const Color(0xFFFFB300).withValues(alpha: 0.12)
                                  : const Color(0xFF00E5FF).withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: (_isPartialBalanceMode || _isInstallmentMode)
                                    ? const Color(0xFFFFB300).withValues(alpha: 0.45)
                                    : const Color(0xFF00E5FF).withValues(alpha: 0.3),
                              ),
                            ),
                            child: Text(
                              _isPartialBalanceMode
                                  ? '🔒 Exact Locked Checkout: ₹${_formatAmount(_quotaService.remainingDue)} (2nd Installment 40% Balance)'
                                  : (_isInstallmentMode && _quotaService.installmentEnabled
                                      ? '🔒 Exact Locked Checkout: ₹${_formatAmount(_currentAmountFor(selectedPlan))} (60% Down • Unlocks 1 TB / 30d • ₹${_formatAmount(_balanceDueFor(selectedPlan))} due later)'
                                      : '🔒 Exact Locked Checkout: ₹${_formatAmount(_currentAmountFor(selectedPlan))} (Full Payment • Instant Full Unlock)'),
                              style: const TextStyle(color: Colors.white, fontSize: 10.5, fontWeight: FontWeight.w600, height: 1.35),
                            ),
                          ),
                          SizedBox(
                            width: double.infinity,
                            height: 44,
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: _isPartialBalanceMode
                                    ? const Color(0xFF22C55E)
                                    : const Color(0xFF00E5FF),
                                foregroundColor: Colors.black,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              ),
                              onPressed: () => _openCashfreeCheckout(selectedPlan),
                              icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                              label: Text(
                                _isPartialBalanceMode
                                    ? 'Pay Remaining 40% (₹${_formatAmount(_quotaService.remainingDue)})'
                                    : (_isInstallmentMode && _quotaService.installmentEnabled
                                        ? 'Pay 60% Down (₹${_formatAmount(_currentAmountFor(selectedPlan))}) via Cashfree'
                                        : 'Pay ₹${_formatAmount(_currentAmountFor(selectedPlan))} via Cashfree'),
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),

                          // Terms of Service & License Policy consent link
                          Wrap(
                            alignment: WrapAlignment.center,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              const Text(
                                'By proceeding, you agree to the ',
                                style: TextStyle(color: Colors.white38, fontSize: 10),
                              ),
                              InkWell(
                                onTap: () => showSlim4KTermsDialog(context),
                                child: const Text(
                                  'Slim4K Terms & License Policy',
                                  style: TextStyle(
                                    color: Color(0xFF00E5FF),
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    decoration: TextDecoration.underline,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),

                          // SECONDARY ROW: Check Status & Copy Link
                          Row(
                            children: [
                              Expanded(
                                child: SizedBox(
                                  height: 36,
                                  child: OutlinedButton.icon(
                                    style: OutlinedButton.styleFrom(
                                      side: BorderSide(color: Colors.white.withValues(alpha: 0.2)),
                                      foregroundColor: Colors.white70,
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                    ),
                                    onPressed: _isChecking ? null : () => _checkPaymentAndAutoActivate(isBackground: false),
                                    icon: _isChecking
                                        ? const SizedBox(
                                            width: 14,
                                            height: 14,
                                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                          )
                                        : const Icon(Icons.refresh_rounded, size: 15),
                                    label: const Text(
                                      'Check Status',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: SizedBox(
                                  height: 36,
                                  child: OutlinedButton.icon(
                                    style: OutlinedButton.styleFrom(
                                      side: BorderSide(color: Colors.white.withValues(alpha: 0.2)),
                                      foregroundColor: Colors.white70,
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                    ),
                                    onPressed: () {
                                      Clipboard.setData(ClipboardData(text: _currentPaymentUrlFor(selectedPlan)));
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                          content: Text('Cashfree Payment Link copied!'),
                                          backgroundColor: Color(0xFF00E5FF),
                                        ),
                                      );
                                    },
                                    icon: const Icon(Icons.copy_rounded, size: 14),
                                    label: const Text(
                                      'Copy Link',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],

                        const SizedBox(height: 14),

                        // Instant WhatsApp Verification Box
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFF161B22),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Row(
                                children: [
                                  Icon(Icons.chat_bubble_outline_rounded, color: Color(0xFF25D366), size: 15),
                                  SizedBox(width: 6),
                                  Text(
                                    'Need Help / Instant Support?',
                                    style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              const Text(
                                'Send payment screenshot or transaction ID with your Google email to WhatsApp for support:',
                                style: TextStyle(color: Colors.white60, fontSize: 10),
                              ),
                              const SizedBox(height: 4),
                              SelectableText(
                                '📱 ${_quotaService.supportPhone}  •  ${_quotaService.payeeName}',
                                style: const TextStyle(
                                  color: Color(0xFF00E5FF),
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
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
            ],
          ),
        ),
      ),
    );
  }
}
