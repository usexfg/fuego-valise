import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Single construction point for OS keychain access.
///
/// Every service that stores secrets must use this factory so the keychain
/// options stay consistent.
///
/// **macOS keychain choice.** The plugin defaults to Apple's data-protection
/// keychain (`usesDataProtectionKeychain: true`). That keychain *requires* the
/// `keychain-access-groups` entitlement AND a valid code-signing identity; on
/// unsigned / ad-hoc local debug builds every read then fails with macOS
/// `errSecMissingEntitlement` **(-34018) "a required entitlement isn't
/// present"**, which would brick PIN entry and wallet creation on first
/// launch. We therefore default to the legacy login keychain
/// (`usesDataProtectionKeychain: false`), which needs no entitlement.
/// Secrets are separately encrypted at rest.
FlutterSecureStorage createSecureStorage({
  bool usesDataProtectionKeychain = false,
}) => FlutterSecureStorage(
  aOptions: const AndroidOptions(encryptedSharedPreferences: true),
  iOptions: const IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
  mOptions: MacOsOptions(
    usesDataProtectionKeychain: usesDataProtectionKeychain,
  ),
);
