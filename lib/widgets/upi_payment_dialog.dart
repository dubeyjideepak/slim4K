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
  int _verifiedCouponDiscount = 0;
  final Map<String, int> _couponPlanPrices = {};
  bool _isCouponApplied = false;
  bool _isVerifyingCoupon = false;
  String? _couponFeedback;
  final TextEditingController _couponController = TextEditingController();

  String get _clientId => _activationService.currentActivation?.clientId ?? '';

  List<StudioPlan> get _plans => _quotaService.plans;

  StudioPlan? get _selectedPlan {
    final list = _plans;
    if (list.isEmpty) return null;
    final idx = _selectedPlanIndex.clamp(0, list.length - 1);
    return list[idx];
  }

  int _currentAmountFor(StudioPlan plan) {
    if (_isCouponApplied) {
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

  int _strikeAmountFor(StudioPlan plan) {
    final activeAmt = _currentAmountFor(plan);
    if (_isCouponApplied && plan.amount > activeAmt) {
      return plan.amount;
    }
    if (plan.originalAmount > activeAmt) {
      return plan.originalAmount;
    }
    return 0;
  }

  String _formatAmount(int numVal) {
    return numVal.toString().replaceAllMapped(
      RegExp(r'(\d+?)(?=(\d\d)+(\d)(?!\d))'),
      (Match m) => '${m[1]},',
    );
  }

  String _formatTb(double tb) =>
      tb == tb.roundToDouble() ? tb.toStringAsFixed(0) : tb.toStringAsFixed(1);

  String _currentPaymentUrlFor(StudioPlan plan) {
    final baseUrl = _isCouponApplied
        ? (plan.cashfreeOfferUrl.isNotEmpty
            ? plan.cashfreeOfferUrl
            : _quotaService.cashfreeOfferUrl)
        : (plan.cashfreeUrl.isNotEmpty
            ? plan.cashfreeUrl
            : _quotaService.cashfreePaymentUrl);

    final separator = baseUrl.contains('?') ? '&' : '?';
    final queryParams = <String>[];

    final user = AuthService().currentUser;
    if (user != null && user.email.isNotEmpty) {
      queryParams.add('customer_email=${Uri.encodeComponent(user.email)}');
    }
    if (_clientId.isNotEmpty) {
      queryParams.add('customer_id=${Uri.encodeComponent(_clientId)}');
    }
    queryParams.add('plan=${Uri.encodeComponent(plan.id)}');
    queryParams.add('amount=${_currentAmountFor(plan)}');
    if (_isCouponApplied && _verifiedCouponCode.isNotEmpty) {
      queryParams.add('coupon=${Uri.encodeComponent(_verifiedCouponCode)}');
    }
    return '$baseUrl$separator${queryParams.join('&')}';
  }

  Future<void> _validateAndApplyCoupon(String code) async {
    final cleanCode = code.trim().toUpperCase();
    if (cleanCode.isEmpty) {
      setState(() {
        _isCouponApplied = false;
        _verifiedCouponCode = '';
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

        final expiresAtStr = fields['expires_at']?['stringValue']?.toString();
        final expiresAt = expiresAtStr != null ? DateTime.tryParse(expiresAtStr) : null;
        final notExpired = expiresAt == null || DateTime.now().isBefore(expiresAt);

        if (isActive && notExpired) {
          final parsedDiscount = _parseFirestoreInt(fields['discount_amount']) ?? _quotaService.couponDiscount;
          final Map<String, int> perPlanOverrides = {};
          for (final plan in _plans) {
            final byPlanKey = _parseFirestoreInt(fields['${plan.id}_price']) ??
                _parseFirestoreInt(fields['plan_${plan.id}_price']);
            if (byPlanKey != null && byPlanKey > 0) {
              perPlanOverrides[plan.id] = byPlanKey;
            }
          }

          if (mounted) {
            setState(() {
              _isCouponApplied = true;
              _verifiedCouponCode = cleanCode;
              _verifiedCouponDiscount = parsedDiscount;
              _couponPlanPrices
                ..clear()
                ..addAll(perPlanOverrides);
              _isVerifyingCoupon = false;
              _couponFeedback = '🎉 Coupon $cleanCode verified! Discounted pricing applied.';
            });
          }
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
        _verifiedCouponDiscount = 0;
        _couponPlanPrices.clear();
        _isVerifyingCoupon = false;
        _couponFeedback = '❌ Invalid or expired coupon code. Standard pricing applies.';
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
        final userPayStatus = userFields['payment_status']?['stringValue']?.toUpperCase();
        final hasPaidFlag = isUserActivated || userPayStatus == 'PAID' || userPayStatus == 'SUCCESS';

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
          _statusFeedback =
              'Payment not detected yet for ${currentUser.email}. Make sure you use the same Google email at Cashfree checkout.';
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
        Process.run('powershell', ['-NoProfile', '-Command', 'Start-Process', '"$targetUrl"']);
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
    final strikeAmt = _strikeAmountFor(plan);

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
                if (strikeAmt > 0) ...[
                  Text(
                    '₹${_formatAmount(strikeAmt)}',
                    style: const TextStyle(
                      color: Colors.white38,
                      fontSize: 10.5,
                      decoration: TextDecoration.lineThrough,
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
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
                  Container(
                    margin: const EdgeInsets.only(bottom: 16),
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

                // Coupon Code Input (Verified directly from Firestore, e.g., provided by sales agent)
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
                                final strikeAmt = _strikeAmountFor(selectedPlan);
                                final savings = _isCouponApplied && selectedPlan.amount > activeAmt
                                    ? selectedPlan.amount - activeAmt
                                    : 0;
                                return Column(
                                  children: [
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment: CrossAxisAlignment.baseline,
                                      textBaseline: TextBaseline.alphabetic,
                                      children: [
                                        if (strikeAmt > 0) ...[
                                          Text(
                                            '₹${_formatAmount(strikeAmt)}',
                                            style: const TextStyle(
                                              color: Colors.white38,
                                              fontSize: 14,
                                              fontWeight: FontWeight.bold,
                                              decoration: TextDecoration.lineThrough,
                                              decorationColor: Colors.redAccent,
                                              decorationThickness: 2.0,
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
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
                                          '/ ${selectedPlan.validityLabel}',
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
                                        _isCouponApplied && savings > 0
                                            ? '🎉 ₹${_formatAmount(savings)} COUPON APPLIED'
                                            : (selectedPlan.badge.isNotEmpty
                                                ? '${selectedPlan.badge} • ${selectedPlan.validityLabel.toUpperCase()}'
                                                : selectedPlan.validityLabel.toUpperCase()),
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

                        // PRIMARY BUTTON: Open Cashfree Checkout
                        if (!_isActivated && selectedPlan != null) ...[
                          SizedBox(
                            width: double.infinity,
                            height: 44,
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF00E5FF),
                                foregroundColor: Colors.black,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              ),
                              onPressed: () => _openCashfreeCheckout(selectedPlan),
                              icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                              label: Text(
                                'Pay ₹${_formatAmount(_currentAmountFor(selectedPlan))} via Cashfree',
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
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
