import 'package:flutter/material.dart';
import '../models/user_profile.dart';
import '../services/auth_service.dart';
import '../services/keychain_service.dart';
import '../services/quota_service.dart';
import '../widgets/terms_dialog.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final AuthService _authService = AuthService();
  final QuotaService _quotaService = QuotaService();
  final KeychainService _keychainService = KeychainService();

  bool _isSigningIn = false;
  String _statusMessage = '';
  String _hardwareClientId = '';

  @override
  void initState() {
    super.initState();
    _loadHardwareId();
    _quotaService.fetchGlobalPricingPolicy();
  }

  Future<void> _loadHardwareId() async {
    final id = await _keychainService.getClientId() ?? '';
    if (mounted) {
      setState(() => _hardwareClientId = id);
    }
  }

  Future<void> _handleGoogleSignIn() async {
    setState(() {
      _isSigningIn = true;
      _statusMessage = 'Opening Google Sign-In in your browser...';
    });

    try {
      final profile = await _authService.signInWithGoogle(
        hardwareClientId: _hardwareClientId,
      );

      if (profile != null && mounted) {
        _navigateToHome(profile);
      } else {
        if (mounted) {
          setState(() {
            _isSigningIn = false;
            _statusMessage = 'Sign-in cancelled or timed out. Please try again.';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSigningIn = false;
          _statusMessage = 'Sign-in error: $e';
        });
      }
    }
  }

  void _navigateToHome(UserProfile profile) {
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF090D13),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Container(
              padding: const EdgeInsets.all(36),
              decoration: BoxDecoration(
                color: const Color(0xFF161B22),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xFF30363D)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.6),
                    blurRadius: 40,
                    offset: const Offset(0, 16),
                  ),
                  BoxShadow(
                    color: const Color(0xFF00E5FF).withValues(alpha: 0.04),
                    blurRadius: 80,
                    spreadRadius: 10,
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // App Brand Header
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF00E5FF), Color(0xFF7C4DFF)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF00E5FF).withValues(alpha: 0.3),
                          blurRadius: 18,
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.video_collection_rounded,
                      color: Colors.white,
                      size: 34,
                    ),
                  ),
                  const SizedBox(height: 18),
                  const Text(
                    'Slim4K Studio',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      fontWeight: FontWeight.w900,
                      letterSpacing: -0.5,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Professional 10x 4K UHD Video Compressor',
                    style: TextStyle(
                      color: Color(0xFF8B949E),
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 28),

                  // Google Account Sign-In Card
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0D1117),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFF30363D)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.verified_user_rounded, color: Color(0xFF00E5FF), size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: ListenableBuilder(
                            listenable: _quotaService,
                            builder: (context, _) {
                              final trialGb = _quotaService.trialLimitGb.toStringAsFixed(0);
                              return Text(
                                'Sign in with your Google account to start your $trialGb GB free trial, or unlock your active Studio Cloud plan linked to your Google email.',
                                style: const TextStyle(
                                  color: Color(0xFFC9D1D9),
                                  fontSize: 12,
                                  height: 1.45,
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),

                  // Official 1-Click "Sign in with Google" Button
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: Colors.black87,
                        elevation: 2,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: _isSigningIn ? null : _handleGoogleSignIn,
                      child: _isSigningIn
                          ? const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                    color: Colors.black87,
                                  ),
                                ),
                                SizedBox(width: 12),
                                Text(
                                  'Connecting...',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                                ),
                              ],
                            )
                          : Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Image.network(
                                  'https://www.gstatic.com/images/branding/product/2x/googleg_48dp.png',
                                  width: 20,
                                  height: 20,
                                  errorBuilder: (_, _, _) => const Icon(
                                    Icons.login_rounded,
                                    size: 20,
                                    color: Colors.black87,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                const Text(
                                  'Sign in with Google',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.2,
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),

                  if (_statusMessage.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    Text(
                      _statusMessage,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: _statusMessage.contains('✓')
                            ? const Color(0xFF00E676)
                            : (_statusMessage.contains('Error') || _statusMessage.contains('Invalid')
                                ? Colors.redAccent
                                : const Color(0xFF00E5FF)),
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],

                  const SizedBox(height: 20),
                  ListenableBuilder(
                    listenable: _quotaService,
                    builder: (context, _) {
                      final decl = (_quotaService.termsDeclaration?.trim().isNotEmpty == true)
                          ? _quotaService.expandTermsTokens(_quotaService.termsDeclaration!.trim())
                          : 'Privacy Declaration: Slim4K does not use, copy, upload, or misuse any user video data. All video processing remains 100% local on your PC.';
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF00E676).withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF00E676).withValues(alpha: 0.35)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(Icons.verified_user_rounded, color: Color(0xFF00E676), size: 17),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                decl,
                                style: const TextStyle(
                                  color: Color(0xFFD1FAE5),
                                  fontSize: 11,
                                  height: 1.4,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),

                  const SizedBox(height: 18),
                  const Divider(color: Color(0xFF30363D)),
                  const SizedBox(height: 12),

                  // Dedicated Slim4K Terms & Studio License Agreement Link
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Text(
                        'By using Slim4K, you agree to our ',
                        style: TextStyle(color: Color(0xFF8B949E), fontSize: 11),
                      ),
                      InkWell(
                        onTap: () => showSlim4KTermsDialog(context),
                        child: const Text(
                          'Terms & License Policy',
                          style: TextStyle(
                            color: Color(0xFF00E5FF),
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
