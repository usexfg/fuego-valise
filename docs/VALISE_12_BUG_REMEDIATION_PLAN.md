# Valise 12-Bug Remediation Plan

**Status:** diagnosis complete — no production fixes applied yet.
**Scope:** the 12 reported Valise issues (alias, swap key, swap daemons, wallet PIN,
EVM keychain, swap settings, change PIN, ΗΞΔŦ buttons, missing address,
subaddress/unlock, mining).
**Constraints:** charts and the CD v12 cover must keep working; no pushes or
destructive deletes without permission; each fix needs a `CHANGELOG.agent.md`
entry and an actual verification run.

---

## 0. Executive summary

Most of the list collapses into three shared root causes plus three independent
gaps:

| # | Shared root cause | Bugs it explains |
|---|---|---|
| 1 | macOS keychain entitlement missing (`-34018`) | EVM wallet creation, swap settings save, PIN records, swap keystore, auth address |
| 2 | `SecurityService._hashPIN` mutates `SensitiveBytes` | New-wallet PIN failure, change-PIN spinner, PIN verification always false |
| 3 | No first-run onboarding; app PIN is not the vault password | No address, subaddress “unlock first”, mining disabled, swap key unavailable, wallet appears “synced but empty” |

Independent gaps:

| # | Gap | Bugs |
|---|---|---|
| 4 | Swap daemons are neither bundled nor single-owner | “Unified not running”, `xfg-swapd` not found, port conflict, offline swaps |
| 5 | Alias registration is a walletd Phase-7 stub | Alias screen navigates and fails even on v12 |
| 6 | Duplicate ΗΞΔŦ mint entry point on Home | Three mint buttons |

**Fix order matters.** Secure storage and PIN correctness must land before
onboarding, because onboarding writes the PIN and the vault envelope. Address,
subaddress and mining are downstream of onboarding. Swaps depend on both the
vault key path and the daemon/binary work. Alias is independent and can ship
last.

---

## 1. Root-cause map (evidence)

| # | Report | Root cause | Evidence | Confidence |
|---|---|---|---|---|
| 1 | Register alias should say v12 only, not open a dead screen | No version gate in the UI; walletd `register_alias` is an unimplemented Phase-7 stub that always errors after the era check | `alias_registration_screen.dart:113` button always enabled; `wallet_service.rs:2115-2121`; `require_alias_era` / `ALIAS_MIN_BLOCK_MAJOR = 12` | High |
| 2 | Fuego private key for swaps must be generatable in Valise | XFG secret is a free-text 64-hex field; no derive/generate action | `swap_settings_screen.dart:697` `_buildXfgKeyTile`; `FuegoVaultService.deriveKeypair(0)` already exists at `fuego_vault_service.dart:411` | High |
| 3 | Unified node not running | No `unifyd` binary is present or bundled; `fuego-suite` submodule is empty; `DaemonManager` only starts unifyd when found | `daemon_manager.dart` unifyd discovery; `fuego-suite/` empty; `unifiedRunning` false unless `_unifyd != null` | High |
| 4 | `xfg-swapd` not found / port conflict | No `xfg-swapd` binary is bundled; `NodeConnection` starts swapd without a config path; `SwapConfigService` spawns a second process on 18902; `_freePort` can kill a Fuego-looking PID | `node_connection.dart:302-308`; `daemon_manager.dart:514`, `:1196-1225`; `swap_config_service.dart:689-724` | High |
| 5 | New Fuego wallet will not register beyond PIN; “bytes are unmodifiable” | `_hashPIN` calls `fillRange` on `SecretKey.extractBytes()`, which returns unmodifiable `SensitiveBytes` | `security_service.dart:574-597`; probe reproduced `Unsupported operation: The bytes are unmodifiable.` | Proven |
| 6 | EVM wallet creation fails `-34018`, “required entitlement not present” | macOS entitlements lack `keychain-access-groups`; the Darwin plugin defaults `usesDataProtectionKeychain: true`, which requires it | `macos/Runner/DebugProfile.entitlements`; `macos/Runner/Release.entitlements`; plugin README 0.3.2 | High |
| 7 | Swap settings never save, spinner forever | `_saveConfig` writes secure storage before its `try` block; a `PlatformException` escapes uncaught; `_startSwapd` has no `try/finally`, so `_isStarting` never resets | `swap_settings_screen.dart:294-346`, `:484-503` | High |
| 8 | Change PIN only spins | Dialog sets `isLoading = true`, awaits `setPIN` with no `try/catch/finally`; `_hashPIN` throws and leaves the spinner. Dialog also accepts 4–5 digits while `setPIN` requires 6–12 numeric | `settings_screen.dart:263-405`; `security_service.dart:113-116`, `:672` | Proven |
| 9 | Three ΗΞΔŦ mint buttons | Home has a third mint entry in the action row; `HeatPlate` and `PortfolioSheet` already provide mint | `home_screen.dart:897-908`; `heat_plate.dart:105`; `portfolio_sheet.dart:453` | High |
| 10 | Chain synced but no wallet address anywhere | App PIN verifies against a PIN record, then `unlockWallet(pin)` tries to decrypt a vault encrypted with the wallet password; the vault stays locked, `address` returns `''`, and Home hides the plate when empty | `pin_entry_screen.dart:147-153`; `fuego_vault_service.dart:90`; `wallet_cubit.dart:240/272/282/401`; `home_screen.dart:379` | High |
| 11 | Subaddress says “unlock wallet first”; no PIN/wallet setup at start | `createSubaddress` requires an unlocked vault and walletd-open state; `PinSetupScreen` is dead code; startup only routes to wallet or PIN; `Vault.get_address(index)` is the legacy scheme and cannot be handed out | `wallet_cubit.dart:449-464`; `receive_screen.dart:99`; `startup_route.dart`; `pin_setup_screen.dart` unreferenced; `fuego-vault/src/lib.rs:74-89` | High |
| 12 | Mining does not work | `canMine` requires a non-empty address; the address is empty for the same locked-vault reason; the pool path itself is reachable | `home_screen.dart:448`; `pool_mining_service.dart`; `loudmining.com:4200` reachable | High |

---

## 2. Workstream A — secure storage and PIN correctness

**Fixes:** #5, #6, #7 (partly), #8.

### A1. Add the macOS keychain entitlement

Add to **both** files:

`macos/Runner/DebugProfile.entitlements`
`macos/Runner/Release.entitlements`

```xml
<key>keychain-access-groups</key>
<array/>
```

This is the documented requirement for `flutter_secure_storage_darwin` when
`usesDataProtectionKeychain` is true (the default in 10.3.1 / darwin 0.3.2).

Also add an iOS `Runner.entitlements` with the same key and wire it through
`CODE_SIGN_ENTITLEMENTS` for Debug/Profile/Release, because the same keychain
path is used on device builds.

**Verification:** fresh install, create an EVM wallet, save swap settings, set a
PIN. All three must stop returning `-34018`.

**Signing caveat:** keychain access groups normally require a provisioning
profile / team prefix. If ad-hoc or unsigned builds still return `-34018`,
the fallback is a single, explicit macOS option:

```dart
const FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
)
```

Do not switch modes silently on an existing install: items written under the
data-protection keychain are not visible in the legacy keychain. Use the
fallback only for fresh development installs, or add a one-time migration.

### A2. Centralize secure-storage construction

Today five call sites construct `const FlutterSecureStorage()` independently:
`SecurityService`, `SwapKeystore`, `EvmAccountService`, `AuthCubit`, and
`SwapSettingsScreen`. Add `lib/services/secure_storage.dart`:

```dart
FlutterSecureStorage createSecureStorage() => const FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
  mOptions: MacOsOptions(usesDataProtectionKeychain: true),
);
```

Replace the five constructors. This gives one place to handle the `-34018`
fallback and prevents future call sites from silently using different
accessibility classes.

Also make `SecurityService._initFailed` resettable. A transient keychain failure
currently disables secure storage for the whole process and makes `hasPIN()`
return false, which is what lets the splash bypass the PIN.

### A3. Fix `_hashPIN` and key zeroization

`security_service.dart:574`:

```dart
final extracted = await secretKey.extractBytes();
final keyBytes = Uint8List.fromList(extracted);
try {
  return base64Encode(keyBytes);
} finally {
  keyBytes.fillRange(0, keyBytes.length, 0);
}
```

`extractBytes()` returns `SensitiveBytes`, which is intentionally unmodifiable.
Copy first, then zero the copy. The original cannot be zeroed through this API;
document that as best-effort.

Apply the same copy-then-zero pattern to the `finally` blocks in
`_encryptBytes` (`:520`) and `_decryptBytes` (`:568`). Those currently throw
inside a `try/catch (_)`, so they are not user-facing, but the zeroization is
currently a no-op.

Add a small helper and unit tests:

```dart
static Future<void> _zeroizeKey(SecretKey? key) async {
  if (key == null) return;
  try {
    final b = Uint8List.fromList(await key.extractBytes());
    b.fillRange(0, b.length, 0);
  } catch (_) {}
}
```

Tests:
- `setPIN('123456')` succeeds.
- `verifyPIN('123456')` is true; `verifyPIN('123457')` is false.
- `setPIN('654321')` then old PIN fails, new PIN succeeds.
- `setPIN('12345')` throws `ArgumentError` and does not write a record.
- Failed-attempt lockout still works.

### A4. Change-PIN dialog: no more infinite spinner

`settings_screen.dart:263-405`:

1. Use the shared PIN policy instead of the dialog's `length < 4` checks.
   Expose `SecurityService.validatePin(String)` (or `pinError`) and call it for
   both the current and new PIN.
2. Add `TextInputFormatter.digitsOnly`, `maxLength: 12`, `counterText: ''`.
3. Wrap the whole async handler:

```dart
try {
  if (hasPin && !await _securityService.verifyPIN(oldPin)) { ... return; }
  await _securityService.setPIN(newPin);
  if (context.mounted) { Navigator.pop(context); ... }
} catch (e) {
  if (context.mounted) {
    setDialogState(() {
      isLoading = false;
      newPinError = e is ArgumentError ? e.message.toString() : 'Failed to update PIN';
    });
  }
}
```

4. Always reset `isLoading` on the failure paths. The current code resets it for
   a wrong old PIN, but not for a thrown `setPIN`.
5. If `hasPin` is false because the PIN record is missing (storage failure), do
   not silently “self-heal” into a new PIN while secure storage is broken. Show
   the storage error and a retry.

Widget tests:
- 4-digit new PIN shows the policy error and does not spin.
- A thrown `setPIN` resets the button and shows an error.
- Successful change pops and shows the snackbar.

---

## 3. Workstream B — first-run onboarding and vault unlock

**Fixes:** #4 (wallet creation ordering), #10, #11, and unblocks #2, #12.

### B1. Decision: device-bound envelope (recommended)

The app PIN must never be treated as the vault password. The vault is encrypted
with a wallet password that may be much stronger than a 6-digit PIN. The
recommended design keeps that separation:

1. On wallet create/restore, generate a random 32-byte **device key** and store
   it in secure storage as `vault_unlock_key_<walletId>` with
   `first_unlock_this_device`.
2. Encrypt the wallet password with AES-GCM under that device key and write
   `{v, nonce, ciphertext, mac}` to a file in app support
   (`vault_unlock_<walletId>.json`). Do **not** store the plaintext password.
3. On PIN success, read the device key, decrypt the envelope, and call
   `vault.unlockActive(password)`.
4. On PIN change, the envelope does not change. On wallet-password change,
   rewrite the envelope.
5. If the envelope is missing (legacy install), prompt for the wallet password
   once, unlock, then create the envelope.

Why not “PIN becomes the vault password”:
- A 6-digit PIN is weak for offline vault brute force, even with PBKDF2 310k.
- Changing the PIN would require re-encrypting the vault or keeping the old
  password around, which creates a second source of truth.
- Existing wallets already have wallet passwords; migration is more complex.

The envelope still trusts the OS keychain. That is the same trust boundary the
app already uses for the PIN record and swap keys, and it keeps the wallet
password out of plaintext storage.

### B2. First-run routing

`startup_route.dart` currently has only `wallet` and `pin`, and
`startupDestination` opens `MainScreen` when a wallet exists but no PIN exists.
Replace it with an explicit matrix:

| State | Destination |
|---|---|
| secure storage unreadable | blocking storage-error screen with Retry / reset guidance — **never** `MainScreen` |
| no wallet, no PIN | onboarding |
| no wallet, stale PIN | onboarding (clear stale PIN after confirmation) |
| wallet, no PIN | onboarding “secure this wallet” step (wallet password + new PIN + envelope) |
| wallet + PIN, no envelope | unlock with wallet password once, then create envelope |
| wallet + PIN + envelope | PIN entry |

Add `StartupDestination.onboarding` and `StartupDestination.storageError`.

Create `lib/screens/onboarding/onboarding_screen.dart`:
- “Create a new wallet” → `CreateNewWalletScreen(firstRun: true)`
- “Restore a wallet” → `RestoreWalletScreen(firstRun: true)`
- After the wallet exists, show the mnemonic backup step, then the PIN step,
  then `MainScreen`.

Reuse `PinSetupScreen` as the PIN step (it is currently dead code) or fold it
into onboarding. Do not leave two different PIN screens with different rules.

### B3. Create the wallet before the PIN

`create_new_wallet_screen.dart:128-166` currently calls
`SecurityService().setPIN(appPin)` before `_createWallet(...)`. If `setPIN`
fails (today it always does), no wallet is created and the user is stuck at the
PIN step.

New order:
1. Create and persist the wallet with its password.
2. Show/confirm the mnemonic.
3. Set the app PIN.
4. Create the vault-unlock envelope.
5. Navigate to `MainScreen`.

If step 3 or 4 fails, the wallet still exists. Show “Wallet created. Set your
PIN to finish securing it.” and allow retry. Never discard a successfully
created wallet because a PIN write failed.

### B4. Make `WalletCubit` tell the truth about lock state

Replace the hardcoded `isUnlocked: true` at
`wallet_cubit.dart:240`, `:272`, `:282`, and `:401` with the actual vault state.
Keep a separate read-access flag if the daemon can serve balances without the
vault; do not overload `isUnlocked`.

Add `WalletState.isVaultUnlocked` (or reuse `isUnlocked` only for the vault and
introduce `hasDaemonReadAccess`). Update the UI gates that currently assume
“daemon reachable” means “wallet unlocked”.

On `_init`, when locked:
- set `address` from `_vault.activeWallet?.address` (the registry cache is
  available while locked),
- set `isUnlocked: false`,
- do not start signing-dependent work (subaddress creation, mining, swap key
  derivation).

### B5. Address plate and unlock prompts

`home_screen.dart:376-379` hides the plate when `addr.isEmpty`. Change it to:
- show the cached registry address with a lock badge when locked,
- show an “Unlock” action that opens the PIN/wallet-password sheet,
- show nothing only when there is genuinely no wallet.

`PinEntryScreen._unlockWallet` (`:147`) should:
1. verify the PIN,
2. read the envelope and unlock the vault,
3. if the envelope is missing, offer “Use wallet password”,
4. only then call `onUnlocked()` and navigate to `MainScreen`.

`WalletProvider.unlockWallet(password)` stays password-based. Add
`unlockWithPin(pin)` or have the screen orchestrate verify + envelope + unlock;
do not pass the PIN to `unlockActive` as if it were the vault password.

### B6. walletd startup

`DaemonManager._startWalletd` passes `--await-wallet` (`:750-751`). That is
correct once onboarding creates a wallet, but on a fresh install it leaves
walletd waiting. Keep it, and make onboarding the only path that opens a wallet;
alternatively gate the flag on “a wallet file exists”. Verify both fresh-install
and existing-wallet startup.

---

## 4. Workstream C — address, subaddress, mining

**Fixes:** #10, #11, #12.

### C1. Address display

Covered by B4/B5. Acceptance:
- Fresh install → onboarding → wallet created → address visible on Home.
- Lock → cached address remains visible with a lock badge.
- Unlock → signing actions become available.
- Receive screen shows the primary address even before a subaddress is created.

### C2. Subaddress creation

Short-term (ships with onboarding):
- `wallet_cubit.dart:449` should return a reason, not `null`, so the UI can
  distinguish “locked”, “walletd unavailable”, “no seed”, and “RPC failed”.
- `receive_screen.dart:99` should not hardcode “unlock your wallet first”. If
  the vault is locked, show the unlock sheet and retry; otherwise show the real
  error.
- Add `WalletCubit.ensureUnlocked()` that opens the PIN/wallet-password flow and
  returns a bool.

Proper local derivation (user requirement: “Fuego FFI should create addresses
locally”):
- Add a Rust FFI function in
  `rust-fuego-wallet/fuego-sdk/fuego-ffi/src/lib.rs`:

```rust
#[no_mangle]
pub unsafe extern "C" fn fuego_vault_derive_subaddress(
    vault_ptr: *const u8,
    vault_len: usize,
    minor: u32,
    testnet: u8,
) -> *mut c_char
```

Implementation:
- deserialize `Vault`,
- `spend = vault.derive_keypair(0)`, `view = vault.derive_keypair(1)`,
- `derive_subaddress_keys(&view.secret, &spend.public, None, 0, minor)`,
- `make_address_with_prefix(&sub.spend_public, &sub.view_public, prefix)`,
- return the Base58 address.

This matches walletd's `Wallet::subaddress(minor)` path
(`scanner.rs:282-299`), which uses the same `(major=0, minor=n)` suite scheme.
Do **not** use `Vault::get_address(index)`; it is the legacy scheme and its own
doc comment says “never hand one out”.

Dart:
- `FuegoNative.vaultDeriveSubaddress(...)`,
- `FuegoVaultService.deriveSubaddress(minor, {testnet})`.

Index ownership:
- When walletd is open, walletd remains the allocator (`create_subaddress`),
  because it also increments `KEY_SUBADDRESS_COUNT`.
- When walletd is unavailable (offline), derive locally and persist the index
  in `SubaddressStore` with `pendingWalletdSync: true`.
- On the next `_ensureWalletdHasVault`, advance walletd's count. The clean way
  is a small walletd RPC `set_subaddress_count` (or `import_subaddress_count`)
  that writes `KEY_SUBADDRESS_COUNT`; the alternative is calling
  `create_subaddress` repeatedly and comparing deterministic addresses. Prefer
  the RPC: it is one write and cannot race the allocator.
- Never hand out a legacy address as a new subaddress.

Tests:
- Rust: fixed seed, compare FFI output with walletd `create_subaddress` for
  minors 1–5 on mainnet and testnet.
- Dart: offline creation persists an index; reopening walletd syncs the count
  without duplicating or skipping an index.
- Manual: receive to a subaddress, see it in walletd's list, sweep legacy funds.

### C3. Mining

After B4, the primary blocker disappears. Still harden the gate:

```dart
final canMine = miningSupported &&
    state.isUnlocked &&          // vault unlocked, not just daemon reachable
    addr != null && addr.isNotEmpty;
```

UI states:
- locked → “UNLOCK TO MINE”, tap opens the unlock sheet;
- no address → “Finish wallet setup to mine”;
- iOS → existing App Store policy message;
- ready → existing start/stop control.

Verify `PoolMiningService` against `loudmining.com:4200` after unlock:
- job received, nonce batches run, share submitted, hashrate updates;
- `fuego_mine_share` rejects malformed blob/target with `ArgumentError`
  (already implemented);
- add a Rust test vector for the 4-byte and 8-byte target paths.

Do not change the iOS policy in this plan.

---

## 5. Workstream D — swaps

**Fixes:** #2, #3, #4, #7.

### D1. Generate the Fuego swap key in Valise

`swap_settings_screen.dart:697` is a free-text 64-hex field. Add:

- **“Use active wallet key”** button:
  - require an unlocked vault; otherwise open the unlock sheet;
  - `final kp = vault.deriveKeypair(0);` and put `kp['secret']` in the field;
  - show a confirmation warning: “This key controls your active Fuego wallet.
    xfg-swapd will store it encrypted in the swap keystore. Anyone with this key
    can spend your XFG.”;
  - persist through `SwapKeystore`, never in `swap_config.json`
    (`generateConfig` already strips secrets).
- Validate 64 hex, non-zero, and not a placeholder.
- Do not log the key.

Tradeoff to document in the UI:
- Phase 1 uses the primary wallet spend key (index 0). It is the only key that
  can spend the wallet's existing funds, so swaps can be funded immediately.
  The cost is that xfg-swapd holds a key that can spend the whole wallet.
- Phase 2 (separate workstream) can derive a dedicated swap key at a reserved
  index, show its address, and require the user to fund it. That isolates swap
  risk but adds a funding step and a second balance to manage.

Recommended Phase 1: primary key with an explicit warning and a confirmation
checkbox. Recommended Phase 2: dedicated swap wallet, not a bare index, so the
UI can show “Swap balance” separately.

### D2. One owner for xfg-swapd

Current state:
- `NodeConnection` calls `startAll(startSwapd: true)` without `swapConfigPath`
  (`node_connection.dart:302-308`).
- `DaemonManager.startAll` already accepts `swapConfigPath` (`:514-517`) and
  `_startSwapd` uses it for the C++ `--swap-config ... --service` path.
- `SwapConfigService.startDaemon` separately spawns a second `xfg-swapd` on
  18902 with `--service` (`swap_config_service.dart:689-724`).
- `DaemonManager._freePort` may kill a Fuego-looking PID (`:109-140`).

Target:
- `DaemonManager` is the sole process owner.
- `NodeConnection` passes the saved swap config path when it exists.
- `SwapConfigService` only writes config/keystore; it does not spawn.
- `SwapSettingsScreen._startSwapd` calls `DaemonManager.startSwapd(configPath)`
  (new public wrapper) and `DaemonManager.stopSwapd()`.
- Before starting, probe 18902:
  - healthy and owned by this app → reuse;
  - healthy and foreign → show “port 18902 is in use by another process”, do
    not kill it;
  - stale Fuego process → kill only after the existing PID/binary checks, and
    log the PID.
- Track the PID started by this app; never kill it through `_freePort`.

### D3. Make Save and Start deterministic

`swap_settings_screen.dart:294`:
- wrap every secure-storage read/write in `try/catch`; return `null` and show a
  specific message on `PlatformException` (including `-34018`);
- validate before writing secrets;
- only return the config path after `generateConfig` succeeds;
- if no counterparty chain is configured, show “Configure at least one
  counterparty chain (BTC, LTC, BCH, EVM, or Monero)” instead of writing a
  config that walletd rejects with “No executable chain is configured”.

`_startSwapd`:
```dart
setState(() => _isStarting = true);
try {
  final path = await _saveConfig();
  if (path == null) return;
  final ok = await daemonManager.startSwapd(configPath: path);
  _showSuccess(ok ? 'xfg-swapd started' : 'Failed to start xfg-swapd');
} catch (e) {
  _showError('Failed to start xfg-swapd: $e');
} finally {
  if (mounted) setState(() => _isStarting = false);
}
```

Also make `SwapConfigService.writeRuntimeConfig` create the file with `0600`
permissions and delete it on stop. The XFG secret is passed to the daemon at
runtime; it must not be world-readable.

### D4. Bundle the daemons (prerequisite for “swap offline”)

The code fixes above cannot make swaps work if the binaries are absent. Current
local state: only `macos/bin/walletd` exists; it is not referenced by Xcode; no
`xfg-swapd` or `unifyd`; `fuego-suite` is empty.

Steps:
1. Initialize the `fuego-suite` submodule and build `unifyd` and `xfg-swapd`.
2. Add both to `scripts/build-and-run.sh` (which already builds/bundles
   `unifyd` and `libfuego_ffi.dylib`, but has no swapd step).
3. Copy them to the app bundle where `_findSwapdBinary` looks:
   - `Contents/MacOS/xfg-swapd`
   - `Contents/Resources/bin/xfg-swapd`
4. Code-sign nested binaries with the app identity (hardened runtime), or macOS
   will refuse to execute them.
5. Add a CI job/step that builds both and fails the build if either is missing.
6. Do the same for `unifyd`; `unifiedRunning` is false because the binary is
   absent, not because the manager logic is wrong.

This is a packaging workstream, not a Dart fix. It should be scheduled before
the “swap offline” acceptance test.

---

## 6. Workstream E — alias v12 gate

**Fixes:** #1 (UX only; registration itself is not implemented).

### E1. Gate the screen

- Load chain info in `AliasRegistrationScreen.initState`.
- `block_major_version >= 12` → era OK.
- `< 12` → banner: “Alias registration requires Fuego block major version 12.
  This chain is at vN.” Disable the button.
- Settings tile subtitle: “Requires chain v12” / “Not yet available”.

`FuegoRPCService.getInfo()` already returns the raw map with
`block_major_version`; `NetworkInfo` drops it. Either add
`blockMajorVersion` to `NetworkInfo`, or add
`Future<int> getBlockMajorVersion()` that reads the raw field. Prefer the
latter to avoid changing every `NetworkInfo` constructor.

### E2. Be honest about registration

Even on v12, walletd's `register_alias` returns
“alias registration is not part of the transaction builder path (Phase 7)”.
Do not enable a button that is guaranteed to fail.

Recommended: add a small walletd RPC `alias_status`:

```json
{
  "block_major_version": 12,
  "min_version": 12,
  "era_ok": true,
  "registration_implemented": false
}
```

The screen uses `era_ok` for the version banner and
`registration_implemented` for the button. When Phase 7 lands, the flag flips
without another UI change.

If adding the RPC is too much for this pass, hardcode a Dart
`kAliasRegistrationImplemented = false` with a comment pointing at
`wallet_service.rs:2115`. Do not pretend registration works.

### E3. Phase 7 (separate workstream)

Implementing alias registration requires a transaction-builder path in walletd:
owner selection (`next_alias_owner`), alias payload, fee, signing, submission.
That is a Rust protocol change, not a UI fix. Keep it out of this remediation
plan; track it separately.

---

## 7. Workstream F — ΗΞΔŦ buttons

**Fixes:** #9.

Three mint entry points exist:
- `HeatPlate` MINT chip (`heat_plate.dart:105`),
- `PortfolioSheet` MINT action (`portfolio_sheet.dart:453`),
- Home middle `_CrownPusher` (`home_screen.dart:897-908`).

Remove the Home middle one. Mint remains reachable from the Heat plate and the
portfolio sheet, so no functionality is lost.

Recommended replacement: a `SWAP` action in the same row, navigating to
`PeerSwapScreen` (the DEX swap UI). That makes the row Send / Swap / Receive,
which is more useful than a third mint entry. If the team prefers a two-button
row, remove the middle child and let `spaceEvenly` center Send/Receive.

Do not remove the HeatPlate or PortfolioSheet mint actions; those are the
contextual mint surfaces.

---

## 8. Sequencing

| Phase | Work | Why first |
|---|---|---|
| 0 | A1 entitlement, A2 storage factory, A3 `_hashPIN`, A4 spinner, F button | Low-risk, unblocks all secure-storage and PIN paths; immediate user relief |
| 1 | B1 envelope, B2 onboarding, B3 create-before-PIN, B4 cubit truth, B5 address/unlock | Fixes the “no address / no setup” cluster and unblocks subaddress, mining, swap key |
| 2 | C2 subaddress FFI + walletd count sync, C3 mining gate, C1 polish | Depends on Phase 1 unlock and address |
| 3 | D1 key generation, D2 daemon ownership, D3 save/start, D4 binary bundling | Depends on Phase 1 for the key and on packaging for a real offline test |
| 4 | E alias gate/status | Independent; can ship any time |
| 5 | Alias Phase 7, dedicated swap wallet, iOS entitlements | Separate workstreams; do not block the remediation |

---

## 9. Acceptance criteria

| # | Fixed when |
|---|---|
| 1 | On a v11 chain the alias screen shows the version requirement and the button is disabled; on v12 the UI does not promise an unimplemented registration |
| 2 | An unlocked wallet can fill the XFG swap key from `deriveKeypair(0)` with a warning, and the key is stored only in the swap keystore |
| 3 | `unifyd` is bundled and `unifiedRunning` becomes true; the UI reports the actual missing binary if it is absent |
| 4 | `xfg-swapd` is bundled, starts exactly once on 18902 with the saved config, and a foreign process on that port is reported rather than killed |
| 5 | Creating a wallet with a 6-digit PIN succeeds; no “bytes are unmodifiable” |
| 6 | EVM wallet creation succeeds on macOS with no `-34018` |
| 7 | Save Configuration completes or shows an error; the Start spinner always resets |
| 8 | Change PIN succeeds or shows a validation/error message; the spinner always resets |
| 9 | Home has no third mint button; Send / Swap / Receive remains |
| 10 | After onboarding, Home shows the wallet address; after lock, the cached address is visible with a lock badge |
| 11 | Subaddress creation works when unlocked; when locked, the UI opens an unlock flow instead of a generic error; offline creation uses the suite scheme, not the legacy scheme |
| 12 | Mining starts when the vault is unlocked and an address exists; locked/no-address states show the correct CTA |

Regression checks:
- Charts still render with live/empty data.
- The CD v12 cover from #17/#18 is unchanged.
- Existing wallets still unlock with their wallet password.
- Legacy subaddress sweep still works.
- No secret is written to `swap_config.json` or logs.

---

## 10. Test plan

### Unit / Dart
- `SecurityService`: set/verify/change PIN, 4–5 digit rejection, lockout,
  `_hashPIN` no mutation, envelope store/read/delete, storage probe retry.
- `StartupDestination`: all six state combinations, especially
  “storage unreadable” and “wallet without PIN”.
- `SwapConfigService`: no-chain validation, secret stripping, runtime config
  permissions, save failure propagation.
- `AliasStatus`: v11 gate, v12 + not implemented, v12 + implemented.
- `WalletCubit`: locked state emits `isUnlocked: false`, cached address is
  exposed, mining gate requires unlock.

### Rust
- `fuego_vault_derive_subaddress` vectors vs walletd `create_subaddress` for
  minors 1–5, mainnet and testnet.
- `fuego_mine_share` 4-byte and 8-byte target vectors.
- `alias_status` response shape (if added).
- `set_subaddress_count` writes and persists `KEY_SUBADDRESS_COUNT` (if added).

### Widget
- Onboarding: create → mnemonic → PIN → Home; restore path.
- PIN entry: correct PIN unlocks; wrong PIN shows error; missing envelope offers
  wallet-password fallback.
- Change PIN: 4-digit rejection, thrown error resets spinner, success snackbar.
- Home: cached address + lock badge; no mint middle button; Send/Swap/Receive.
- Swap settings: save error snackbar; start spinner reset.

### Manual matrix (macOS)
1. Fresh install, no keychain items → onboarding.
2. Create wallet with 6-digit PIN → address visible, mining enabled.
3. Lock → cached address visible, mining disabled, subaddress prompts unlock.
4. Change PIN → succeeds; old PIN fails.
5. Create a second wallet → existing PIN verified, new wallet unlocks.
6. EVM wallet → no `-34018`.
7. Swap settings → save, generate XFG key, start swapd, stop swapd.
8. Alias on v11 → disabled with version message.
9. Restore wallet from mnemonic → address matches.
10. Kill/restart app → PIN entry, envelope unlock, address restored.

### CI
- `flutter analyze`, `flutter test`.
- Rust `cargo test` for the FFI and crypto crates.
- macOS build includes `unifyd` and `xfg-swapd`; fail if missing.
- Existing Windows/Linux jobs stay green.

---

## 11. Risks and rollback

| Risk | Mitigation |
|---|---|
| Keychain entitlement still fails on ad-hoc builds | Test with the real signing identity; if blocked, use the explicit legacy-keychain fallback only for fresh dev installs and document the migration |
| Envelope migration locks out existing users | Never delete the old password path; if the envelope is missing/corrupt, prompt for the wallet password and recreate it |
| `isUnlocked` semantics change breaks read-only screens | Introduce a separate `hasDaemonReadAccess` flag and audit every `state.isUnlocked` use |
| Local subaddress index collides with walletd | Walletd remains the allocator when open; offline indices sync through `set_subaddress_count` before any new allocation |
| Swap key custody warning is ignored | Require an explicit confirmation; consider a dedicated swap wallet as the default in a later release |
| Bundling daemons bloats the app / breaks signing | Build in CI, sign nested binaries, and add a size check; keep the existing `_findSwapdBinary` search paths |
| Killing a foreign process on 18902 | Probe first, never kill non-owned PIDs, log the decision |
| Alias gate is mistaken for registration support | Use `registration_implemented: false` and copy that says “not yet available” |

Rollback:
- Each phase is independently revertible.
- A1/A3/A4 are small, isolated diffs.
- B1 adds a new path; the old wallet-password unlock remains.
- C2 adds a new FFI symbol; walletd-only creation remains the fallback.
- D4 is packaging only; the app still runs without swapd, with a clear error.

---

## 12. Decisions needed

| ID | Decision | Recommendation |
|---|---|---|
| D1 | Vault unlock design | Device-bound envelope (random key in keychain, encrypted wallet password in a file). Keeps the PIN separate from vault encryption and avoids re-encrypting the vault on PIN change. |
| D2 | Fuego swap key source | Phase 1: primary wallet spend key (index 0) with an explicit warning. Phase 2: dedicated swap wallet with its own funded address. |
| D3 | Swap daemon ownership | `DaemonManager` sole owner; `SwapConfigService` writes config only; `NodeConnection` passes `swapConfigPath`. |
| D4 | Home middle mint button | Replace with `SWAP` → `PeerSwapScreen`; keep HeatPlate and PortfolioSheet mint actions. |
| D5 | Alias scope | Gate only now, with an honest “not yet available” state; implement the Phase-7 transaction builder separately. |
| D6 | Local subaddress FFI | Add it now for offline creation, but keep walletd as the allocator when it is open and sync the count. |

---

## 13. File-by-file change list

| File | Change |
|---|---|
| `macos/Runner/DebugProfile.entitlements` | add `keychain-access-groups` |
| `macos/Runner/Release.entitlements` | add `keychain-access-groups` |
| `ios/Runner/Runner.entitlements` (new) | add `keychain-access-groups`; wire `CODE_SIGN_ENTITLEMENTS` |
| `lib/services/secure_storage.dart` (new) | one storage factory with consistent options and `-34018` fallback |
| `lib/services/security_service.dart` | fix `_hashPIN`; copy-then-zero; resettable storage probe; shared PIN policy; envelope methods |
| `lib/screens/settings/settings_screen.dart` | change-PIN try/catch/finally; shared validation; alias tile copy |
| `lib/screens/auth/pin_entry_screen.dart` | verify PIN → envelope unlock; wallet-password fallback |
| `lib/screens/auth/pin_setup_screen.dart` | reuse in onboarding or remove |
| `lib/screens/splash_screen.dart` | onboarding/storage-error routing |
| `lib/screens/startup_route.dart` | add `onboarding` and `storageError` destinations |
| `lib/screens/onboarding/onboarding_screen.dart` (new) | create/restore first-run flow |
| `lib/screens/settings/create_new_wallet_screen.dart` | create wallet before PIN; envelope after PIN |
| `lib/providers/wallet_provider.dart` | `unlockWithPin`/envelope path; keep password unlock |
| `lib/bloc/wallet/wallet_cubit.dart` | real `isUnlocked`; cached address; subaddress reason enum; mining gate |
| `lib/screens/home/home_screen.dart` | address plate lock state; remove middle mint; mining CTA |
| `lib/screens/transactions/receive_screen.dart` | unlock flow instead of hardcoded error |
| `lib/ffi/fuego_native.dart` | `vaultDeriveSubaddress` binding |
| `lib/services/fuego_vault_service.dart` | `deriveSubaddress`; cached address getter |
| `rust-fuego-wallet/fuego-sdk/fuego-ffi/src/lib.rs` | `fuego_vault_derive_subaddress` |
| `rust-fuego-wallet/core/src/wallet_service.rs` | `set_subaddress_count`, `alias_status` (optional) |
| `rust-fuego-wallet/core/src/server.rs` | expose new RPCs |
| `lib/services/swap_config_service.dart` | stop spawning; config validation; runtime config permissions |
| `lib/services/daemon_manager.dart` | public `startSwapd`/`stopSwapd`; single-instance probe; safe port handling |
| `lib/services/node_connection.dart` | pass `swapConfigPath` |
| `lib/screens/settings/swap_settings_screen.dart` | generate key; save/start try/finally; error copy |
| `lib/screens/settings/alias_registration_screen.dart` | v12 gate + capability state |
| `lib/services/fuego_rpc_service.dart` | `getBlockMajorVersion` / `aliasStatus` |
| `scripts/build-and-run.sh` | build/bundle/sign `xfg-swapd` and `unifyd` |
| `macos/Runner.xcodeproj/project.pbxproj` | bundle backends or add a copy-files phase |
| `.github/workflows/*` | require both daemons in the macOS build |

---

## 14. What not to do

- Do not make `FuegoVaultService.address` return the cached address for signing
  paths. Keep a separate `cachedAddress` getter.
- Do not treat `isUnlocked` as “daemon reachable”. Add a separate read-access
  flag.
- Do not pass the app PIN to `unlockActive` as the vault password.
- Do not write the XFG secret, WIFs, or keystore passphrase to
  `swap_config.json` or logs.
- Do not kill a process on 18902 just because it looks like Fuego; verify
  ownership first.
- Do not hand out `Vault.get_address(index)` as a new subaddress; it is the
  legacy scheme.
- Do not enable alias registration on v12 until walletd's transaction builder
  exists.
- Do not push or delete branches without permission.

---

## 15. Definition of done

- All 12 acceptance criteria pass on macOS with a real signing identity.
- `flutter analyze` and `flutter test` pass.
- Rust FFI/crypto tests pass.
- The macOS bundle contains `unifyd` and `xfg-swapd`, both signed and runnable.
- Charts and the CD v12 cover are visually unchanged.
- `CHANGELOG.agent.md` has one entry per landed phase, with the verification
  command/output recorded.
