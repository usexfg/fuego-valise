import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:provider/provider.dart';

import '../../bloc/wallet/wallet_cubit.dart';
import '../../providers/wallet_provider.dart';
import '../../services/fuego_vault_service.dart';
import '../../services/security_service.dart';
import '../../utils/theme.dart';
import '../../widgets/fuego_logo.dart';
import 'auth/pin_entry_screen.dart';
import 'main/main_screen.dart';
import 'settings/create_new_wallet_screen.dart';
import 'settings/restore_wallet_screen.dart';

/// First-run entry point.
///
/// [existingWallet] is true when a wallet file already exists but no app PIN
/// was ever set (an install that predates PIN onboarding, or a create flow
/// interrupted after the wallet was written). In that case only the PIN step
/// is shown — never a second wallet.
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key, this.existingWallet = false});

  final bool existingWallet;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _confirmController = TextEditingController();
  late bool _needsPin = widget.existingWallet;
  bool _isLoading = false;
  String? _error;

  @override
  void dispose() {
    _pinController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _openCreate() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const CreateNewWalletScreen()));
    await _afterWalletSetup();
  }

  Future<void> _openRestore() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const RestoreWalletScreen()));
    await _afterWalletSetup();
  }

  Future<void> _afterWalletSetup() async {
    if (!mounted) return;
    final walletProvider = context.read<WalletProvider>();
    final hasWallet = await walletProvider.hasWalletData();
    final hasPin = await SecurityService().hasPIN();
    if (!mounted) return;

    if (!hasWallet) return;
    if (!hasPin) {
      setState(() => _needsPin = true);
      return;
    }
    await _enterWallet();
  }

  Future<void> _savePin() async {
    final pin = _pinController.text.trim();
    final confirm = _confirmController.text.trim();
    final policyError = SecurityService.validatePin(pin);
    if (policyError != null) {
      setState(() => _error = policyError);
      return;
    }
    if (pin != confirm) {
      setState(() => _error = 'PINs do not match');
      return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      await SecurityService().setPIN(pin);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = 'Could not save PIN: $e';
      });
      return;
    }
    if (!mounted) return;
    await _enterWallet();
  }

  Future<void> _enterWallet() async {
    if (!mounted) return;
    final vault = context.read<FuegoVaultService>();
    if (vault.isUnlocked) {
      try {
        await context.read<WalletCubit>().onUnlocked();
      } catch (_) {}
      if (!mounted) return;
      Navigator.of(
        context,
      ).pushReplacement(MaterialPageRoute(builder: (_) => const MainScreen()));
    } else {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const PinEntryScreen()),
      );
    }
  }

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
                  const FuegoLogo(size: 96),
                  const SizedBox(height: 24),
                  Text(
                    _needsPin
                        ? 'Secure your wallet'
                        : 'Welcome to Fuego Valise',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _needsPin
                        ? 'Your wallet is saved on this device, but it has no '
                              'app PIN yet. Set one to protect the app and '
                              'enable quick unlock.'
                        : 'Create a new wallet or restore one from your '
                              'recovery phrase. Your keys never leave this '
                              'device.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 15,
                      height: 1.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 32),
                  if (_needsPin) ..._pinFields() else ..._welcomeActions(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _welcomeActions() => [
    SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton(
        onPressed: _isLoading ? null : _openCreate,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.primaryColor,
          foregroundColor: Colors.white,
        ),
        child: const Text(
          'Create a new wallet',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
      ),
    ),
    const SizedBox(height: 14),
    SizedBox(
      width: double.infinity,
      height: 52,
      child: OutlinedButton(
        onPressed: _isLoading ? null : _openRestore,
        style: OutlinedButton.styleFrom(
          foregroundColor: AppTheme.textPrimary,
          side: BorderSide(color: AppTheme.primaryColor.withOpacity(0.5)),
        ),
        child: const Text(
          'Restore from recovery phrase',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
      ),
    ),
  ];

  List<Widget> _pinFields() => [
    TextField(
      controller: _pinController,
      obscureText: true,
      keyboardType: TextInputType.number,
      maxLength: 12,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(12),
      ],
      decoration: const InputDecoration(
        labelText: 'New PIN (6–12 digits)',
        counterText: '',
        border: OutlineInputBorder(),
      ),
    ),
    const SizedBox(height: 16),
    TextField(
      controller: _confirmController,
      obscureText: true,
      keyboardType: TextInputType.number,
      maxLength: 12,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(12),
      ],
      decoration: const InputDecoration(
        labelText: 'Confirm PIN',
        counterText: '',
        border: OutlineInputBorder(),
      ),
    ),
    if (_error != null) ...[
      const SizedBox(height: 12),
      Text(
        _error!,
        textAlign: TextAlign.center,
        style: const TextStyle(color: AppTheme.errorColor, fontSize: 13),
      ),
    ],
    const SizedBox(height: 24),
    SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton(
        onPressed: _isLoading ? null : _savePin,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.primaryColor,
          foregroundColor: Colors.white,
        ),
        child: _isLoading
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : const Text(
                'Save PIN',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
      ),
    ),
    const SizedBox(height: 12),
    const Text(
      'The PIN unlocks the app. Your wallet password still decrypts the '
      'wallet file and is never stored in plaintext.',
      textAlign: TextAlign.center,
      style: TextStyle(fontSize: 12, color: AppTheme.textMuted),
    ),
  ];
}
