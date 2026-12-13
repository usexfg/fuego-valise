/// Where the app goes after splash.
///
/// There is deliberately no direct "wallet" destination: a wallet is never
/// auto-unlocked on cold start. The user either finishes onboarding (create /
/// restore / set the missing PIN) or proves the PIN, which unwraps the
/// device-bound vault envelope.
enum StartupDestination { onboarding, pin, storageError }

/// A PIN prompt is only for a PIN that was actually stored, or for a check
/// that could not prove the wallet is unprotected.
///
/// [storageReadable] false means the keyring never opened. Neither a PIN nor a
/// wallet password can be checked in that state, so the app must show a
/// blocking storage error instead of pretending this is a fresh install.
///
/// When the store did open:
/// - no wallet (or an unknown wallet check without a PIN) → onboarding;
/// - wallet + PIN (or an active lockout) → PIN;
/// - wallet without a PIN → onboarding's "secure this wallet" step.
StartupDestination startupDestination({
  required bool storageReadable,
  required bool walletKnown,
  required bool hasWallet,
  required bool hasPin,
  required bool lockedOut,
}) {
  if (!storageReadable) return StartupDestination.storageError;
  // A lockout can only exist after a PIN was stored; never bypass it just
  // because the wallet probe came back empty or unknown.
  if (lockedOut) return StartupDestination.pin;
  if (!walletKnown) {
    return hasPin ? StartupDestination.pin : StartupDestination.onboarding;
  }
  if (!hasWallet) return StartupDestination.onboarding;
  if (hasPin) return StartupDestination.pin;
  return StartupDestination.onboarding;
}
