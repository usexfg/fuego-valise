import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/screens/startup_route.dart';

void main() {
  test('a readable store with no wallet starts onboarding', () {
    expect(
      startupDestination(
        storageReadable: true,
        walletKnown: true,
        hasWallet: false,
        hasPin: false,
        lockedOut: false,
      ),
      StartupDestination.onboarding,
    );
  });

  test('a stored PIN on an existing wallet asks to unlock', () {
    expect(
      startupDestination(
        storageReadable: true,
        walletKnown: true,
        hasWallet: true,
        hasPin: true,
        lockedOut: false,
      ),
      StartupDestination.pin,
    );
  });

  test('a wallet with no PIN goes to the onboarding PIN step', () {
    expect(
      startupDestination(
        storageReadable: true,
        walletKnown: true,
        hasWallet: true,
        hasPin: false,
        lockedOut: false,
      ),
      StartupDestination.onboarding,
    );
  });

  test('an active lockout still asks for the PIN', () {
    expect(
      startupDestination(
        storageReadable: true,
        walletKnown: true,
        hasWallet: false,
        hasPin: false,
        lockedOut: true,
      ),
      StartupDestination.pin,
    );
  });

  test('an unreadable keyring blocks with a storage error', () {
    expect(
      startupDestination(
        storageReadable: false,
        walletKnown: false,
        hasWallet: false,
        hasPin: false,
        lockedOut: false,
      ),
      StartupDestination.storageError,
    );
  });

  test('an unknown wallet check with a PIN still requires the PIN', () {
    expect(
      startupDestination(
        storageReadable: true,
        walletKnown: false,
        hasWallet: false,
        hasPin: true,
        lockedOut: false,
      ),
      StartupDestination.pin,
    );
  });

  test('an unknown wallet check without a PIN starts onboarding', () {
    expect(
      startupDestination(
        storageReadable: true,
        walletKnown: false,
        hasWallet: false,
        hasPin: false,
        lockedOut: false,
      ),
      StartupDestination.onboarding,
    );
  });
}
