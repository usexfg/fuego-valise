import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:animated_text_kit/animated_text_kit.dart';
import '../main.dart' as app;
import '../providers/wallet_provider.dart';
import '../services/security_service.dart';
import '../utils/theme.dart';

import '../widgets/fuego_logo.dart';
import 'auth/pin_entry_screen.dart';
import 'node/node_status.dart';
import 'onboarding_screen.dart';
import 'startup_route.dart';
import 'storage_error_screen.dart';
import '../../utils/xfg_ticker.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with TickerProviderStateMixin {
  late AnimationController _fadeController;
  late AnimationController _slideController;
  late Animation<double> _fadeAnimation;
  late Animation<Offset> _slideAnimation;

  bool _isInitializing = true;
  String _initMessage = 'Initializing Fuego Valise...';
  String _versionString = '';
  String? _daemonWarning;

  @override
  void initState() {
    super.initState();
    _setupAnimations();
    _loadVersion();
    _initializeApp();
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      setState(() {
        _versionString =
            'Fuego Valise v${info.version} • Privacy Bank & Purchasing Power Chain';
      });
    } catch (_) {
      setState(() {
        _versionString =
            'Fuego Valise v5.11.0 • Privacy Bank & Purchasing Power Chain';
      });
    }
  }

  void _setupAnimations() {
    _fadeController = AnimationController(
      duration: const Duration(milliseconds: 1500),
      vsync: this,
    );

    _slideController = AnimationController(
      duration: const Duration(milliseconds: 800),
      vsync: this,
    );

    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _fadeController, curve: Curves.easeInOut),
    );

    _slideAnimation =
        Tween<Offset>(begin: const Offset(0, 0.5), end: Offset.zero).animate(
          CurvedAnimation(parent: _slideController, curve: Curves.easeOutBack),
        );

    // Start animations
    _fadeController.forward();
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) _slideController.forward();
    });
  }

  Future<void> _initializeApp() async {
    var hasPIN = false;
    var isLocked = false;
    var hasWallet = false;
    var walletKnown = false;
    try {
      // Splash visible for at least 3 seconds
      await Future.delayed(const Duration(seconds: 3));
      if (!mounted) return;

      setState(() {
        _initMessage = 'Checking wallet status...';
      });

      final warning = splashWarning(
        app.daemonError == null ? null : app.nodeConnection.lastEndpoints,
        failed: app.daemonError != null,
      );
      if (warning != null) {
        setState(() {
          _daemonWarning = warning;
        });
      }

      final securityService = SecurityService();
      final walletProvider = Provider.of<WalletProvider>(
        context,
        listen: false,
      );

      // Do NOT clear lockout unconditionally — that bypasses brute-force protection.
      // isLockedOut() already clears only if expired; stale lockout must persist until expiry.
      final storageReadable = await securityService.secureStorageReadable(
        retry: true,
      );
      if (storageReadable) {
        try {
          hasWallet = await walletProvider.hasWalletData();
          walletKnown = true;
        } catch (e) {
          debugPrint('Wallet check failed — requiring the PIN');
        }
        hasPIN = await securityService.hasPIN();
        isLocked = await securityService.isLockedOut();
      } else {
        debugPrint(
          'Secure storage is unreadable — blocking until the keychain opens',
        );
      }

      await Future.delayed(const Duration(milliseconds: 800));
      if (!mounted) return;

      setState(() => _isInitializing = false);

      final destination = startupDestination(
        storageReadable: storageReadable,
        walletKnown: walletKnown,
        hasWallet: hasWallet,
        hasPin: hasPIN,
        lockedOut: isLocked,
      );
      if (destination == StartupDestination.pin) {
        if (isLocked) {
          Duration? remain;
          try {
            remain = await securityService.lockoutRemaining();
          } catch (_) {
            remain = null;
          }
          setState(() {
            _initMessage = remain != null
                ? 'Too many attempts — try again in ${remain.inMinutes}m ${remain.inSeconds % 60}s'
                : 'Wallet locked — try again later';
          });
          await Future.delayed(const Duration(milliseconds: 1500));
          if (!mounted) return;
        }
        _navigateToScreen(const PinEntryScreen());
        return;
      }
      if (destination == StartupDestination.storageError) {
        _navigateToScreen(const StorageErrorScreen());
        return;
      }
      _navigateToScreen(OnboardingScreen(existingWallet: hasWallet && !hasPIN));
    } catch (e) {
      if (!mounted) return;
      // A failure after a PIN or lockout was confirmed must not skip the gate.
      if (isLocked || hasPIN) {
        _navigateToScreen(const PinEntryScreen());
        return;
      }
      if (hasWallet) {
        _navigateToScreen(const OnboardingScreen(existingWallet: true));
        return;
      }
      _navigateToScreen(const StorageErrorScreen());
    }
  }

  void _navigateToScreen(Widget screen) {
    Navigator.of(context).pushReplacement(
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) => screen,
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          return FadeTransition(opacity: animation, child: child);
        },
        transitionDuration: const Duration(milliseconds: 800),
      ),
    );
  }

  @override
  void dispose() {
    _fadeController.dispose();
    _slideController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(gradient: AppTheme.backgroundGradient),
        child: SafeArea(
          child: Column(
            children: [
              Expanded(
                flex: 3,
                child: Center(
                  child: FadeTransition(
                    opacity: _fadeAnimation,
                    child: SlideTransition(
                      position: _slideAnimation,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          // Fuego Logo
                          Container(
                            width: 120,
                            height: 120,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: AppTheme.primaryGradient,
                              boxShadow: [
                                BoxShadow(
                                  color: AppTheme.primaryColor.withOpacity(0.4),
                                  blurRadius: 20,
                                  spreadRadius: 2,
                                ),
                              ],
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(8.0),
                              child: Image.asset(
                                'assets/logo/fuegologo.png',
                                fit: BoxFit.contain,
                              ),
                            ),
                          ),
                          const SizedBox(height: 32),
                          // App Name with animation
                          AnimatedTextKit(
                            animatedTexts: [
                              TypewriterAnimatedText(
                                'Fuego (XFG) Wallet',
                                textStyle: const TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.bold,
                                  color: AppTheme.textPrimary,
                                  letterSpacing: 2,
                                ),
                                speed: const Duration(milliseconds: 100),
                              ),
                            ],
                            totalRepeatCount: 1,
                          ),
                          const SizedBox(height: 16),
                          // Brand
                          Text(
                            'HEATWAVE v1.11.0 (Suite) Release',
                            style: TextStyle(
                              fontSize: 20,
                              color: AppTheme.primaryColor,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 2,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'feat HEARTH Floor | DeXFG',
                            style: TextStyle(
                              fontSize: 14,
                              color: AppTheme.textSecondary,
                              fontWeight: FontWeight.w300,
                              letterSpacing: 1,
                            ),
                          ),
                          const SizedBox(height: 12),
                          // Swap pair
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: AppTheme.surfaceColor,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: AppTheme.primaryColor.withOpacity(0.3),
                                width: 1,
                              ),
                            ),
                            child: Text(
                              'XFG + ΗΞΔŦ',
                              style: TextStyle(
                                fontSize: 13,
                                color: AppTheme.primaryColor,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 1.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                flex: 1,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    // Loading indicator
                    const CircularProgressIndicator(
                      valueColor: AlwaysStoppedAnimation<Color>(
                        AppTheme.primaryColor,
                      ),
                      strokeWidth: 3,
                    ),
                    const SizedBox(height: 24),
                    // Status text
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      child: Text(
                        _initMessage,
                        key: ValueKey(_initMessage),
                        style: const TextStyle(
                          fontSize: 14,
                          color: AppTheme.textSecondary,
                          fontWeight: FontWeight.w400,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                    // Daemon error banner
                    if (_daemonWarning != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        margin: const EdgeInsets.symmetric(horizontal: 32),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: AppTheme.warningColor.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: AppTheme.warningColor.withValues(alpha: 0.3),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.warning_amber_rounded,
                              color: AppTheme.warningColor,
                              size: 16,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _daemonWarning!,
                                style: const TextStyle(
                                  color: AppTheme.warningColor,
                                  fontSize: 12,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              // Footer
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    if (_versionString.isNotEmpty) ...[
                      Text(
                        _versionString,
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTheme.primaryColor.withOpacity(0.7),
                          fontWeight: FontWeight.w400,
                          letterSpacing: 0.5,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                    ],
                    Text(
                      'Based upon the CryptoNote protocol',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textMuted,
                        fontWeight: FontWeight.w300,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.security,
                          size: 16,
                          color: AppTheme.successColor,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Sovereign • Untraceable • Purchasing Power',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTheme.textMuted,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ],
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

// Custom animated logo widget for more sophisticated animation
class AnimatedFuegoLogo extends StatefulWidget {
  const AnimatedFuegoLogo({super.key});

  @override
  State<AnimatedFuegoLogo> createState() => _AnimatedFuegoLogoState();
}

class _AnimatedFuegoLogoState extends State<AnimatedFuegoLogo>
    with SingleTickerProviderStateMixin {
  late AnimationController _pulseController;
  late Animation<double> _pulseAnimation;

  @override
  void initState() {
    super.initState();

    _pulseController = AnimationController(
      duration: const Duration(milliseconds: 2000),
      vsync: this,
    );

    _pulseAnimation = Tween<double>(begin: 0.8, end: 1.2).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );

    _pulseController.repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _pulseAnimation,
      builder: (context, child) {
        return Transform.scale(
          scale: _pulseAnimation.value,
          child: const FuegoLogo(size: 120),
        );
      },
    );
  }
}
