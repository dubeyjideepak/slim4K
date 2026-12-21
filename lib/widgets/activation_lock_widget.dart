import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../models/app_activation.dart';
import '../services/activation_service.dart';
import '../services/auth_service.dart';

class ActivationLockWidget extends StatefulWidget {
  final ClientActivation activation;
  final VoidCallback onReactivated;

  const ActivationLockWidget({
    super.key,
    required this.activation,
    required this.onReactivated,
  });

  @override
  State<ActivationLockWidget> createState() => _ActivationLockWidgetState();
}

class _ActivationLockWidgetState extends State<ActivationLockWidget> {
  final ActivationService _activationService = ActivationService();
  final AuthService _authService = AuthService();
  bool _isChecking = false;
  bool _isSigningOut = false;
  String? _statusFeedback;

  Future<void> _checkStatus() async {
    setState(() {
      _isChecking = true;
      _statusFeedback = null;
    });

    try {
      final updated = await _activationService.verifyAndSync(forceOnline: true);
      if (updated.isActive &&
          (updated.status == ActivationStatus.active ||
              updated.status == ActivationStatus.offlineGrace)) {
        widget.onReactivated();
      } else if (mounted) {
        final msg = updated.deactivationReason?.trim().isNotEmpty == true
            ? updated.deactivationReason!.trim()
            : 'Unable to re-activate right now. Please sign in again with your Google account or check your internet connection.';
        setState(() => _statusFeedback = msg);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: Colors.redAccent,
            duration: const Duration(seconds: 4),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        const msg = 'Connection failed: Please check internet connection.';
        setState(() => _statusFeedback = msg);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(msg),
            backgroundColor: Colors.redAccent,
            duration: Duration(seconds: 3),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isChecking = false);
      }
    }
  }

  Future<void> _signInWithGoogleAgain() async {
    setState(() {
      _isSigningOut = true;
      _statusFeedback = null;
    });
    try {
      await _authService.signOut();
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSigningOut = false;
          _statusFeedback = 'Could not switch account: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final is15DayExpiry = widget.activation.status == ActivationStatus.deactivatedExpired;
    final primaryColor = is15DayExpiry ? Colors.amber : Colors.redAccent;
    final dateFormat = DateFormat('yyyy-MM-dd HH:mm:ss');

    return Scaffold(
      backgroundColor: const Color(0xFF090D13),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 580),
            child: Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: const Color(0xFF161B22),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: primaryColor.withValues(alpha: 0.4), width: 1.5),
                boxShadow: [
                  BoxShadow(
                    color: primaryColor.withValues(alpha: 0.1),
                    blurRadius: 30,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // Icon
                  Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: primaryColor.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                      border: Border.all(color: primaryColor.withValues(alpha: 0.4), width: 2),
                    ),
                    child: Icon(
                      is15DayExpiry ? Icons.timer_off_rounded : Icons.lock_outline_rounded,
                      color: primaryColor,
                      size: 38,
                    ),
                  ),
                  const SizedBox(height: 20),

                  // Title
                  Text(
                    is15DayExpiry ? '15-Day Offline Limit Exceeded' : 'App Deactivated',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.8,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 10),

                  // Subtitle explanation
                  Text(
                    is15DayExpiry
                        ? ((widget.activation.deactivationReason?.contains('24 hours') ?? false)
                            ? widget.activation.deactivationReason!
                            : 'This installation has remained offline for more than 15 days. As per security policy, access is locked until verified with the license server.')
                        : (widget.activation.deactivationReason?.isNotEmpty == true
                            ? widget.activation.deactivationReason!
                            : 'Access for this installation has been deactivated by the administrator.'),
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 13,
                      height: 1.5,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),

                  // Metadata Card
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0D1117),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFF30363D)),
                    ),
                    child: Column(
                      children: [
                        _infoRow('Product', 'Slim4K Studio Edition'),
                        const Divider(color: Color(0xFF21262D), height: 18),
                        _infoRow('Platform', widget.activation.platform.toUpperCase()),
                        const Divider(color: Color(0xFF21262D), height: 18),
                        _infoRow('Status', is15DayExpiry ? 'Offline Limit Exceeded' : 'License Verification Required'),
                        const Divider(color: Color(0xFF21262D), height: 18),
                        _infoRow('Last Sync', dateFormat.format(widget.activation.lastHeartbeat.toLocal())),
                      ],
                    ),
                  ),

                  const SizedBox(height: 24),

                  if (_statusFeedback != null && _statusFeedback!.isNotEmpty) ...[
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 14),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: BoxDecoration(
                        color: primaryColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: primaryColor.withValues(alpha: 0.4)),
                      ),
                      child: Text(
                        _statusFeedback!,
                        style: TextStyle(color: primaryColor, fontSize: 12, height: 1.4),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],

                  // Primary Re-login with Google (Gmail) Button
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: Colors.black87,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: (_isChecking || _isSigningOut) ? null : _signInWithGoogleAgain,
                      icon: _isSigningOut
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black87),
                            )
                          : const Icon(Icons.login_rounded, size: 20, color: Colors.black87),
                      label: Text(
                        _isSigningOut ? 'Opening Sign-In...' : 'Sign In with Google / Switch Gmail',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ),
                  ),

                  const SizedBox(height: 12),

                  // Secondary Reactivate / Re-verify Button
                  SizedBox(
                    width: double.infinity,
                    height: 46,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF00E5FF),
                        side: const BorderSide(color: Color(0xFF00E5FF)),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: (_isChecking || _isSigningOut) ? null : _checkStatus,
                      icon: _isChecking
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF00E5FF)),
                            )
                          : const Icon(Icons.refresh_rounded, size: 20),
                      label: Text(
                        _isChecking ? 'Verifying License...' : 'Check Status & Re-activate',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: const TextStyle(color: Colors.white54, fontSize: 12)),
        Text(value, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
      ],
    );
  }
}
