import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Single construction point for OS keychain access.
///
/// Every service that stores secrets must use this factory so the keychain
/// options stay consistent. On macOS the data-protection keychain requires the
/// `keychain-access-groups` entitlement (see `macos/Runner/*.entitlements`);
/// without it every write fails with `-34018`.
FlutterSecureStorage createSecureStorage() => const FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
  mOptions: MacOsOptions(usesDataProtectionKeychain: true),
);
