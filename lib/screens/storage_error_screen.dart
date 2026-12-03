import 'package:flutter/material.dart';

import '../utils/theme.dart';
import '../widgets/fuego_logo.dart';
import 'splash_screen.dart';

/// Blocking screen shown when the OS keychain cannot be opened.
///
/// Neither the PIN nor a wallet password can be verified without the keychain,
/// so starting the wallet UI would only produce misleading failures. Retry
/// re-runs the startup probe from scratch.
class StorageErrorScreen extends StatelessWidget {
  const StorageErrorScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(gradient: AppTheme.backgroundGradient),
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const FuegoLogo(size: 88),
                  const SizedBox(height: 28),
                  const Icon(
                    Icons.lock_outline,
                    color: AppTheme.errorColor,
                    size: 48,
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Secure storage unavailable',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Fuego Valise could not open the system keychain, so your '
                    'PIN and wallet password cannot be checked. Nothing has '
                    'been deleted.\n\n'
                    'On macOS, allow keychain access for Fuego Valise (or '
                    'sign in to the login keychain), then retry. Restarting '
                    'the app also retries.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.55,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 28),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(context).pushReplacement(
                          MaterialPageRoute(
                            builder: (_) => const SplashScreen(),
                          ),
                        );
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.primaryColor,
                        foregroundColor: Colors.white,
                      ),
                      child: const Text(
                        'Retry',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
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
}
