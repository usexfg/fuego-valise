import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../core/core.dart';
import '../../models/heat_amm.dart';
import '../../models/subaddress.dart';
import '../../services/fuego_rpc_service.dart';
import '../../services/fuego_vault_service.dart';
import '../../services/security_service.dart';

class WalletState extends Equatable {
  final bool isLoading;
  final bool isConnected;
  final bool isSyncing;
  final bool isUnlocked;

  /// What walletd's `wallet_status` last said.
  final bool walletOpen;
  final String? error;
  final int balance;
  final int unlockedBalance;
  final int unlockedHeatBalance;
  final int lockedHeatBalance;

  /// False when walletd does not report HEAT at all (older build). The zeros in
  /// [unlockedHeatBalance] then mean *unread*, not *empty*.
  final bool heatBalanceAvailable;
  final String? address;
  final String? alias;
  final double syncProgress;
  final bool isSynced;
  final List<FuegoTransaction> transactions;
  final int blockHeight;
  final int peerCount;
  final int scannedHeight;
  final List<Subaddress> subaddresses;

  /// Unspent funds on old-scheme sub-addresses, waiting to be swept.
  final int legacySubaddressBalance;

  /// Funds in the wallet an older walletd generated for itself (master_seed.bin),
  /// which the recovery phrase does not restore. Swept into this wallet.
  final int legacyWalletBalance;

  const WalletState({
    this.isLoading = false,
    this.isConnected = false,
    this.isSyncing = false,
    this.isUnlocked = false,
    this.walletOpen = false,
    this.error,
    this.balance = 0,
    this.unlockedBalance = 0,
    this.unlockedHeatBalance = 0,
    this.lockedHeatBalance = 0,
    this.heatBalanceAvailable = false,
    this.address,
    this.alias,
    this.syncProgress = 0,
    this.isSynced = false,
    this.transactions = const [],
    this.blockHeight = 0,
    this.peerCount = 0,
    this.scannedHeight = 0,
    this.subaddresses = const [],
    this.legacySubaddressBalance = 0,
    this.legacyWalletBalance = 0,
  });

  WalletState copyWith({
    bool? isLoading,
    bool? isConnected,
    bool? isSyncing,
    bool? isUnlocked,
    bool? walletOpen,
    String? error,
    bool clearError = false,
    int? balance,
    int? unlockedBalance,
    int? unlockedHeatBalance,
    int? lockedHeatBalance,
    bool? heatBalanceAvailable,
    String? address,
    String? alias,
    double? syncProgress,
    bool? isSynced,
    List<FuegoTransaction>? transactions,
    int? blockHeight,
    int? peerCount,
    int? scannedHeight,
    List<Subaddress>? subaddresses,
    int? legacySubaddressBalance,
    int? legacyWalletBalance,
  }) => WalletState(
    isLoading: isLoading ?? this.isLoading,
    isConnected: isConnected ?? this.isConnected,
    isSyncing: isSyncing ?? this.isSyncing,
    isUnlocked: isUnlocked ?? this.isUnlocked,
    walletOpen: walletOpen ?? this.walletOpen,
    error: clearError ? null : (error ?? this.error),
    balance: balance ?? this.balance,
    unlockedBalance: unlockedBalance ?? this.unlockedBalance,
    unlockedHeatBalance: unlockedHeatBalance ?? this.unlockedHeatBalance,
    lockedHeatBalance: lockedHeatBalance ?? this.lockedHeatBalance,
    heatBalanceAvailable: heatBalanceAvailable ?? this.heatBalanceAvailable,
    address: address ?? this.address,
    alias: alias ?? this.alias,
    syncProgress: syncProgress ?? this.syncProgress,
    isSynced: isSynced ?? this.isSynced,
    transactions: transactions ?? this.transactions,
    blockHeight: blockHeight ?? this.blockHeight,
    peerCount: peerCount ?? this.peerCount,
    scannedHeight: scannedHeight ?? this.scannedHeight,
    subaddresses: subaddresses ?? this.subaddresses,
    legacySubaddressBalance:
        legacySubaddressBalance ?? this.legacySubaddressBalance,
    legacyWalletBalance: legacyWalletBalance ?? this.legacyWalletBalance,
  );

  double get balanceXfg => balance / atomicPerCoin;
  double get unlockedBalanceXfg => unlockedBalance / atomicPerCoin;
  double get unlockedHeatXfg => unlockedHeatBalance / atomicPerCoin;
  double get lockedHeatXfg => lockedHeatBalance / atomicPerCoin;
  double get totalHeatXfg =>
      (unlockedHeatBalance + lockedHeatBalance) / atomicPerCoin;

  @override
  List<Object?> get props => [
    isLoading,
    isConnected,
    isSyncing,
    isUnlocked,
    walletOpen,
    error,
    balance,
    unlockedBalance,
    unlockedHeatBalance,
    lockedHeatBalance,
    heatBalanceAvailable,
    address,
    alias,
    syncProgress,
    isSynced,
    transactions,
    blockHeight,
    peerCount,
    scannedHeight,
    subaddresses,
    legacySubaddressBalance,
    legacyWalletBalance,
  ];
}

class WalletCubit extends Cubit<WalletState> {
  final FuegoDaemonClient _daemon;
  final FuegoRPCService? _rpcService;
  final FuegoVaultService? _vault;
  final Future<void>? _backendReady;
  final SecurityService _security;
  final SubaddressStore _subaddressStore = SubaddressStore();
  Timer? _pollTimer;
  Timer? _openTimer;

  bool get _vaultUnlocked => _vault?.isUnlocked ?? false;

  /// Vault address walletd was last given the seed for; null when walletd is not
  /// known to hold the unlocked vault (never opened, restarted, or locked).
  String? _walletdOpenFor;

  WalletCubit(
    this._daemon, {
    FuegoRPCService? rpcService,
    FuegoVaultService? vault,
    Future<void>? backendReady,
    SecurityService? security,
  }) : _rpcService = rpcService,
       _vault = vault,
       _backendReady = backendReady,
       _security = security ?? SecurityService(),
       super(const WalletState()) {
    _vault?.addLockListener(_onVaultLocked);
    // Separate from the status poll, which starts only after a first refresh.
    _openTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => checkWalletOpen(),
    );
    _init();
  }

  Future<void> checkWalletOpen() async {
    var open = false;
    try {
      open = await _daemon.walletStatus();
    } catch (_) {}
    if (!isClosed) emit(state.copyWith(walletOpen: open));
  }

  /// Hands walletd the seed again, also when it was thought to hold it.
  Future<void> reopenWallet() async {
    _walletdOpenFor = null;
    await _ensureWalletdHasVault();
    await checkWalletOpen();
  }

  void _onVaultLocked() {
    _walletdOpenFor = null;
    unawaited(_daemon.closeWallet().catchError((_) {}));
  }

  /// Hands walletd the vault seed so it scans, receives and sends with the
  /// vault's keys. Returns whether walletd holds the unlocked vault.
  Future<bool> _ensureWalletdHasVault({bool force = false}) async {
    final v = _vault;
    if (v == null || !v.isUnlocked || v.address.isEmpty) return false;
    if (!force && _walletdOpenFor == v.address) return true;
    final seed = v.getSeed();
    if (seed == null || seed.isEmpty) return false;
    try {
      await _daemon.openWallet(seed);
      _walletdOpenFor = v.address;
      // Each wallet has its own walletd state: re-register old-scheme
      // sub-addresses with it (a no-op when already known).
      final legacy = _subaddressStore.legacy;
      if (legacy.isNotEmpty) {
        await _daemon.registerLegacySubaddresses(
          legacy.map((s) => s.index).toList(),
        );
        await _subaddressStore.markLegacyRegistered();
      }
      return true;
    } catch (e) {
      _log('[wallet] walletd open_wallet failed: $e');
      _walletdOpenFor = null;
      return false;
    }
  }

  /// Balance of the unlocked vault from walletd. walletd checks the keys, so a
  /// walletd serving any other wallet is reopened with the vault, never shown.
  Future<Map<String, dynamic>?> _scanVaultBalance(int startHeight) async {
    final v = _vault!;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (!await _ensureWalletdHasVault(force: attempt > 0)) return null;
      try {
        return await _daemon.scanBalance(
          viewSecret: v.viewSecretKey!,
          spendPublic: v.spendPublicKey!,
          startHeight: startHeight,
          batchSize: 500,
        );
      } on WalletdWalletMismatch {
        _walletdOpenFor = null;
      }
    }
    return null;
  }

  Future<void> _init() async {
    await _subaddressStore.load();
    emit(state.copyWith(subaddresses: _subaddressStore.subaddresses));
    if (_backendReady != null) {
      await _backendReady;
    }

    // Read-only wallet data comes from walletd. The optional Flutter vault is
    // only needed for local key operations and must not hide daemon state.
    emit(state.copyWith(isUnlocked: _vaultUnlocked));
    await refreshWallet();
    _startPolling();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (isClosed) return;
      _pollStatus();
    });
  }

  Future<void> _pollStatus() async {
    if (isClosed) return;
    try {
      final info = await _daemon.getInfo();
      final peers = await _daemon.getPeerCount();
      final walletHeight = await _daemon.getWalletHeight();
      final blockchainHeight = info.height;
      final progress = blockchainHeight > 0
          ? (walletHeight / blockchainHeight).clamp(0.0, 1.0)
          : 0.0;
      emit(
        state.copyWith(
          blockHeight: blockchainHeight,
          peerCount: peers,
          scannedHeight: walletHeight,
          syncProgress: progress,
          isSynced: progress >= 1.0,
          isSyncing: progress < 1.0,
          isConnected: true,
          isUnlocked: _vaultUnlocked,
        ),
      );
    } catch (_) {}
  }

  Future<void> onUnlocked() async {
    if (_vault == null || !_vault!.isUnlocked) return;
    emit(
      state.copyWith(
        isUnlocked: true,
        address: _vault!.address,
        clearError: true,
      ),
    );
    await refreshWallet();
  }

  Future<void> lock() async {
    _vault?.lock();
    emit(WalletState(address: _vault?.cachedAddress, alias: state.alias));
  }

  void _log(String msg) {
    if (kDebugMode) debugPrint(msg);
  }

  Future<void> refreshWallet() async {
    _log('[wallet] refreshWallet starting');
    emit(state.copyWith(isLoading: true, isSyncing: true, clearError: true));

    for (var attempt = 0; attempt < 15; attempt++) {
      try {
        NetworkInfo? info;
        int peers = 0;
        try {
          info = await _daemon.getInfo();
        } catch (e) {
          _log('[wallet] getInfo failed attempt $attempt');
        }
        try {
          peers = await _daemon.getPeerCount();
        } catch (_) {}

        String addr = '';
        int bal = 0;
        int unlocked = 0;
        List<FuegoTransaction> txs = [];

        if (_vault != null && _vault!.cachedAddress.isNotEmpty) {
          addr = _vault!.cachedAddress;
        } else {
          try {
            addr = await _daemon.getWalletAddress();
          } catch (_) {}
        }

        int scannedH = state.scannedHeight;
        if (_vault != null &&
            _vault!.isUnlocked &&
            _vault!.viewSecretKey != null &&
            _vault!.spendPublicKey != null) {
          // No fallback to walletd's getBalance: if the key check failed, that
          // balance would belong to some other wallet.
          bal = state.balance;
          unlocked = state.unlockedBalance;
          try {
            final scan = await _scanVaultBalance(scannedH);
            if (scan != null) {
              bal = scan['balance'] as int? ?? 0;
              unlocked =
                  scan['unlocked_balance'] as int? ??
                  scan['unlockedBalance'] as int? ??
                  bal;
              scannedH = scan['scanned_height'] as int? ?? scannedH;
            }
          } catch (e) {
            _log('[wallet] scanBalance failed: $e');
          }
        } else {
          try {
            final d = await _daemon.getBalanceDetailed();
            bal = d.available + d.locked;
            unlocked = d.available;
          } catch (_) {
            try {
              bal = await _daemon.getBalance();
              unlocked = bal;
            } catch (_) {}
          }
        }

        try {
          txs = await _daemon.getTransactions(count: 50);
        } catch (_) {}

        await _syncSubaddresses();

        // Fetch ΗΞΔŦ balance
        int unlockedHeat = 0;
        int lockedHeat = 0;
        var heatAvailable = false;
        if (_rpcService != null) {
          try {
            final heat = await _rpcService!.getHeatBalance();
            unlockedHeat = heat.unlockedHeat;
            lockedHeat = heat.lockedHeat;
            // The call succeeded; there is no per-balance availability flag.
            heatAvailable = true;
          } catch (_) {}
        }

        int walletHeight = 0;
        try {
          walletHeight = await _daemon.getWalletHeight();
        } catch (_) {}

        final blockchainHeight = info?.height ?? 0;
        final progress = blockchainHeight > 0
            ? (walletHeight / blockchainHeight).clamp(0.0, 1.0)
            : 0.0;

        emit(
          state.copyWith(
            isLoading: false,
            isSyncing: progress < 1.0,
            isConnected: true,
            // The vault is the lock authority; daemon read access is not an
            // unlocked wallet.
            isUnlocked: _vaultUnlocked,
            blockHeight: blockchainHeight,
            address: addr.isNotEmpty ? addr : state.address,
            balance: bal,
            unlockedBalance: unlocked,
            unlockedHeatBalance: unlockedHeat,
            lockedHeatBalance: lockedHeat,
            heatBalanceAvailable: heatAvailable,
            peerCount: peers,
            transactions: txs,
            syncProgress: progress,
            isSynced: progress >= 1.0,
            scannedHeight: scannedH,
            clearError: true,
          ),
        );
        return;
      } catch (e) {
        if (attempt < 14) {
          await Future.delayed(const Duration(seconds: 3));
        }
      }
    }

    emit(
      state.copyWith(
        isLoading: false,
        isSyncing: false,
        isConnected: false,
        error: 'Daemon not available',
      ),
    );
  }

  Future<String> getAddress() async {
    if (_vault != null && _vault!.cachedAddress.isNotEmpty) {
      return _vault!.cachedAddress;
    }
    try {
      return await _daemon.getWalletAddress();
    } catch (_) {
      return state.address ?? '';
    }
  }

  /// Sub-addresses come from fuego_walletd, which derives them with fuego-suite's
  /// scheme and scans them with the wallet's one view key. Old-scheme entries
  /// are registered once so walletd finds (and can sweep) funds sent to them.
  Future<Subaddress?> createSubaddress(String label) async {
    try {
      if (!await _ensureWalletdHasVault()) return null;
      final (index, address) = await _daemon.createSubaddress();
      final sub = await _subaddressStore.add(
        index: index,
        address: address,
        label: label,
      );
      emit(state.copyWith(subaddresses: _subaddressStore.subaddresses));
      return sub;
    } catch (e) {
      _log('[wallet] createSubaddress failed: $e');
      return null;
    }
  }

  Future<void> _syncSubaddresses() async {
    // Only while walletd holds the vault: its list is then the vault's.
    if (_walletdOpenFor == null) return;
    try {
      final r = await _daemon.getSubaddresses();
      final current = [
        for (final e in (r['subaddresses'] as List<dynamic>? ?? const []))
          if (e is Map<String, dynamic> &&
              e['index'] is int &&
              e['address'] is String)
            (e['index'] as int, e['address'] as String),
      ];
      await _subaddressStore.reconcile(current);
      final legacyBalance = (r['legacy'] as List<dynamic>? ?? const [])
          .fold<int>(
            0,
            (sum, e) =>
                sum + ((e as Map<String, dynamic>)['balance'] as int? ?? 0),
          );
      final legacyWallet = await _daemon.getLegacyWallet();
      emit(
        state.copyWith(
          subaddresses: _subaddressStore.subaddresses,
          legacySubaddressBalance: legacyBalance,
          legacyWalletBalance: legacyWallet?['balance'] as int? ?? 0,
        ),
      );
    } catch (e) {
      _log('[wallet] sub-address sync failed: $e');
    }
  }

  /// Moves funds from the wallet an older walletd generated for itself into this
  /// wallet. Returns the tx hash (null: nothing confirmed to move) and how many
  /// outputs are left for another sweep.
  Future<(String?, int)> sweepLegacyWallet() async {
    if (!await _ensureWalletdHasVault()) {
      throw const FuegoRpcException('wallet is locked');
    }
    final result = await _daemon.sweepLegacyWallet();
    await refreshWallet();
    return result;
  }

  /// Moves funds on old-scheme sub-addresses to the main address. Returns the
  /// transaction hash, or null when nothing was confirmed there yet.
  Future<String?> sweepLegacySubaddresses() async {
    if (!await _ensureWalletdHasVault()) {
      throw const FuegoRpcException('wallet is locked');
    }
    final tx = await _daemon.sweepLegacySubaddresses();
    await refreshWallet();
    return tx;
  }

  Future<void> removeSubaddress(Subaddress sub) async {
    await _subaddressStore.remove(sub.index, legacy: sub.legacy);
    emit(state.copyWith(subaddresses: _subaddressStore.subaddresses));
  }

  Future<void> updateSubaddressLabel(Subaddress sub, String label) async {
    await _subaddressStore.updateLabel(sub.index, label, legacy: sub.legacy);
    emit(state.copyWith(subaddresses: _subaddressStore.subaddresses));
  }

  /// Send requires a verified PIN. Default mixin is 7 (not 0).
  Future<String> sendTransaction({
    required String address,
    required double amount,
    required double fee,
    required String pin,
    int mixin = 7,
  }) async {
    if (!state.isUnlocked && !(_vault?.isUnlocked ?? false)) {
      throw StateError('Wallet is locked');
    }
    final pinOk = await _security.verifyPIN(pin);
    if (!pinOk) {
      throw StateError('Invalid PIN');
    }
    if (amount <= 0) {
      throw ArgumentError('Amount must be positive');
    }
    if (fee < 0) {
      throw ArgumentError('Fee cannot be negative');
    }
    final totalAtomic = ((amount + fee) * atomicPerCoin).round();
    if (totalAtomic > state.unlockedBalance) {
      throw StateError('Insufficient unlocked balance (including fee)');
    }

    // walletd signs with whatever wallet it has open: make sure it is this one.
    if (_vault != null && !await _ensureWalletdHasVault()) {
      throw StateError('Wallet backend is not ready for this wallet');
    }
    final req = SendTransactionRequest(
      address: address,
      amount: amount,
      fee: fee,
      mixin: mixin,
    );
    final txHash = await _daemon.sendTransaction(req);
    if (txHash.isEmpty) {
      throw StateError('Empty transaction hash');
    }
    unawaited(refreshWallet());
    return txHash;
  }

  /// Send ΗΞΔŦ to another address. Requires verified PIN.
  Future<String> sendHeat({
    required String address,
    required double amount,
    required double fee,
    required String pin,
    int mixin = 4,
  }) async {
    if (!state.isUnlocked && !(_vault?.isUnlocked ?? false)) {
      throw StateError('Wallet is locked');
    }
    final pinOk = await _security.verifyPIN(pin);
    if (!pinOk) {
      throw StateError('Invalid PIN');
    }
    if (amount <= 0) {
      throw ArgumentError('Amount must be positive');
    }
    if (fee < 0) {
      throw ArgumentError('Fee cannot be negative');
    }
    final totalAtomic = ((amount + fee) * atomicPerCoin).round();
    if (totalAtomic > state.unlockedHeatBalance) {
      throw StateError('Insufficient unlocked ΗΞΔŦ balance (including fee)');
    }

    if (_rpcService == null) {
      throw StateError('Wallet RPC service not available');
    }
    final txHash = await _rpcService!.sendHeat(
      address: address,
      amount: (amount * atomicPerCoin).round(),
      fee: (fee * atomicPerCoin).round(),
      mixin: mixin,
    );
    if (txHash.isEmpty) {
      throw StateError('Empty transaction hash');
    }
    unawaited(refreshWallet());
    return txHash;
  }

  /// Mint ΗΞΔŦ by burning XFG. Amount in display units.
  Future<Map<String, dynamic>> mintHeat({
    required double xfgAmount,
    required String pin,
  }) async {
    if (!state.isUnlocked && !(_vault?.isUnlocked ?? false)) {
      throw StateError('Wallet is locked');
    }
    final pinOk = await _security.verifyPIN(pin);
    if (!pinOk) {
      throw StateError('Invalid PIN');
    }
    if (xfgAmount <= 0) {
      throw ArgumentError('Amount must be positive');
    }
    final totalAtomic = (xfgAmount * atomicPerCoin).round();
    if (totalAtomic > state.unlockedBalance) {
      throw StateError('Insufficient unlocked XFG balance');
    }
    if (_rpcService == null) {
      throw StateError('Wallet RPC service not available');
    }
    // heat_minted = xfg_burned (1:1 at launch, server validates ratio)
    final result = await _rpcService!.heatMint(
      xfgBurned: totalAtomic,
      heatMinted: totalAtomic,
      fee: 0,
      mixin: 4,
    );
    unawaited(refreshWallet());
    return result;
  }

  /// Fetch ΗΞΔŦ metrics: supply, redemption price (TWAP), treasury, CD yield
  Future<HeatMetrics> getHeatMetrics() async =>
      HeatMetrics.fromJson(await _daemon.getHeatMetricsRaw());

  Future<void> refreshTransactions() async {
    try {
      final txs = await _daemon.getTransactions(count: 50);
      emit(state.copyWith(transactions: txs));
    } catch (_) {}
  }

  void clearError() => emit(state.copyWith(clearError: true));

  @override
  Future<void> close() {
    _pollTimer?.cancel();
    _openTimer?.cancel();
    return super.close();
  }
}
