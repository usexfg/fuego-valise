import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../core/core.dart';
import '../../models/hearth_estimate.dart';
import '../../models/heat_amm.dart';
import '../../models/subaddress.dart';
import '../../services/fuego_rpc_service.dart';
import '../../services/fuego_vault_service.dart';
import '../../services/security_service.dart';
import '../../services/walletd_auth.dart';
import '../../services/walletd_health.dart';

class WalletState extends Equatable {
  final bool isLoading;
  final bool isConnected;
  final bool isSyncing;
  final bool isUnlocked;
  final String? error;
  final int balance;
  final int unlockedBalance;
  final int unlockedHeatBalance;
  final int lockedHeatBalance;
  final int lpShares;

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
    this.error,
    this.balance = 0,
    this.unlockedBalance = 0,
    this.unlockedHeatBalance = 0,
    this.lockedHeatBalance = 0,
    this.lpShares = 0,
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
    String? error,
    bool clearError = false,
    int? balance,
    int? unlockedBalance,
    int? unlockedHeatBalance,
    int? lockedHeatBalance,
    int? lpShares,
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
    error: clearError ? null : (error ?? this.error),
    balance: balance ?? this.balance,
    unlockedBalance: unlockedBalance ?? this.unlockedBalance,
    unlockedHeatBalance: unlockedHeatBalance ?? this.unlockedHeatBalance,
    lockedHeatBalance: lockedHeatBalance ?? this.lockedHeatBalance,
    lpShares: lpShares ?? this.lpShares,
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
  double get lpSharesWhole => lpShares / atomicPerCoin;
  double get totalHeatXfg =>
      (unlockedHeatBalance + lockedHeatBalance) / atomicPerCoin;

  @override
  List<Object?> get props => [
    isLoading,
    isConnected,
    isSyncing,
    isUnlocked,
    error,
    balance,
    unlockedBalance,
    unlockedHeatBalance,
    lockedHeatBalance,
    lpShares,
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

  bool get _vaultUnlocked => _vault?.isUnlocked ?? false;

  /// Vault address walletd was last given the seed for; null when walletd is not
  /// known to hold the unlocked vault (never opened, restarted, or locked).
  String? _walletdOpenFor;

  Future<void>? _refresh;
  bool _readAgain = false;
  bool _polling = false;
  bool _nodeWasReady = false;

  /// Height the wallet was scanned to when its balance was last read.
  int? _balanceReadAt;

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
    _init();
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
    if (!WalletdAuth.walletdHoldsItsPort()) return false;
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
    if (isClosed) return;
    emit(state.copyWith(subaddresses: _subaddressStore.subaddresses));
    if (_backendReady != null) {
      await _backendReady;
      if (isClosed) return;
    }

    // Read-only wallet data comes from walletd. The optional Flutter vault is
    // only needed for local key operations and must not hide daemon state.
    emit(state.copyWith(isUnlocked: _vaultUnlocked));
    await refreshWallet();
    if (!isClosed) _startPolling();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (isClosed) return;
      pollStatus();
    });
  }

  /// Follows walletd and its node, gives a restarted walletd the vault back and
  /// reads the balance again when the chain has moved.
  @visibleForTesting
  Future<void> pollStatus() async {
    if (_polling) return;
    _polling = true;
    try {
      final health = await _readHealth();
      if (isClosed || health == null) return;
      final staysOpenAfterLock =
          _vault != null && !_vaultUnlocked && health.wallet != null;
      if (staysOpenAfterLock) {
        await _daemon.closeWallet().catchError((_) {});
        return;
      }
      final walletMissing = _vaultUnlocked && health.wallet == null;
      final chainMoved =
          health.wallet?.height != _balanceReadAt ||
          health.node.isReady != _nodeWasReady;
      _nodeWasReady = health.node.isReady;
      if (walletMissing || (_vaultUnlocked && chainMoved)) {
        await refreshWallet(quietly: true);
      }
    } finally {
      _polling = false;
    }
  }

  /// Null when walletd does not answer; the state then says so.
  Future<WalletdHealth?> _readHealth() async {
    try {
      final health = await _daemon.getHealth();
      if (!isClosed) emit(_withHealth(health));
      return health;
    } catch (e) {
      _log('[wallet] walletd does not answer: $e');
      if (!isClosed) {
        emit(
          state.copyWith(
            isConnected: false,
            isSyncing: false,
            isSynced: false,
            peerCount: 0,
            isUnlocked: _vaultUnlocked,
          ),
        );
      }
      return null;
    }
  }

  WalletState _withHealth(WalletdHealth health) {
    final node = health.node;
    final wallet = health.wallet;
    final target = node.targetHeight > node.height
        ? node.targetHeight
        : node.height;
    final scanned = wallet?.height ?? 0;
    final synced =
        node.isReady && wallet != null && !wallet.isSyncing && scanned > 0;
    return state.copyWith(
      isConnected: node.isReady,
      blockHeight: node.height,
      peerCount: node.peers,
      scannedHeight: scanned,
      syncProgress: synced
          ? 1.0
          : target > 0
          ? (scanned / target).clamp(0.0, 1.0)
          : 0.0,
      isSynced: synced,
      isSyncing: wallet != null && !synced,
      isUnlocked: _vaultUnlocked,
    );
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

  /// Reads everything the wallet screens show. A call made while another runs
  /// makes that one read once more, so no caller is left with older figures.
  Future<void> refreshWallet({bool quietly = false}) {
    if (!quietly) emit(state.copyWith(isLoading: true, clearError: true));
    _readAgain = true;
    return _refresh ??= _refreshUntilCurrent().whenComplete(() {
      _refresh = null;
      if (!isClosed) emit(state.copyWith(isLoading: false));
    });
  }

  Future<void> _refreshUntilCurrent() async {
    while (_readAgain && !isClosed) {
      _readAgain = false;
      await _refreshOnce();
    }
  }

  Future<void> _refreshOnce() async {
    final health = await _readHealth();
    if (isClosed) return;
    final address = _vault?.cachedAddress ?? '';
    if (address.isNotEmpty && address != state.address) _showWallet(address);
    if (health == null) return;

    final readAt = health.wallet?.height;
    if (_vault == null) {
      await _readAddressAndBalance();
    } else if (_vaultUnlocked) {
      if (!await _readVaultBalance()) return;
    } else {
      return;
    }
    await _readTransactions();
    await _syncSubaddresses();
    await _readHeatBalance();
    _balanceReadAt = readAt;
  }

  /// Another wallet, or this one on another network: none of the figures on
  /// screen are its own.
  void _showWallet(String address) {
    _balanceReadAt = null;
    emit(
      (state.address ?? '').isEmpty
          ? state.copyWith(address: address)
          : state.copyWith(
              address: address,
              balance: 0,
              unlockedBalance: 0,
              transactions: const [],
              heatBalanceAvailable: false,
            ),
    );
  }

  Future<bool> _readVaultBalance() async {
    try {
      final scan = await _scanVaultBalance(state.scannedHeight);
      if (scan == null || isClosed || !_vaultUnlocked) return false;
      final unlocked = scan['balance'] as int? ?? 0;
      emit(
        state.copyWith(
          unlockedBalance: unlocked,
          balance:
              unlocked +
              (scan['pending'] as int? ?? 0) +
              (scan['immature'] as int? ?? 0),
          scannedHeight: scan['scanned_height'] as int?,
        ),
      );
      return true;
    } catch (e) {
      _log('[wallet] scanBalance failed: $e');
      return false;
    }
  }

  Future<void> _readAddressAndBalance() async {
    try {
      final address = await _daemon.getWalletAddress();
      final balance = await _daemon.getBalanceDetailed();
      if (isClosed) return;
      emit(
        state.copyWith(
          address: address,
          balance: balance.available + balance.locked,
          unlockedBalance: balance.available,
        ),
      );
    } catch (e) {
      _log('[wallet] balance failed: $e');
    }
  }

  Future<void> _readTransactions() async {
    try {
      final transactions = await _daemon.getTransactions(count: 50);
      if (!isClosed) emit(state.copyWith(transactions: transactions));
    } catch (e) {
      _log('[wallet] transactions failed: $e');
    }
  }

  Future<void> _readHeatBalance() async {
    final rpc = _rpcService;
    if (rpc == null) return;
    try {
      final heat = await rpc.getHeatBalance();
      if (isClosed) return;
      emit(
        state.copyWith(
          unlockedHeatBalance: heat.unlockedHeat,
          lockedHeatBalance: heat.lockedHeat,
          lpShares: heat.lpShares,
          heatBalanceAvailable: true,
        ),
      );
    } catch (e) {
      _log('[wallet] HEAT balance failed: $e');
      if (!isClosed) emit(state.copyWith(heatBalanceAvailable: false));
    }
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

  /// Send requires a verified PIN.
  Future<String> sendTransaction({
    required String address,
    required double amount,
    required double fee,
    required String pin,
    int mixin = defaultMixin,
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
  /// The whole amount arrives; the network fee is paid in XFG.
  Future<String> sendHeat({
    required String address,
    required double amount,
    required String pin,
    int mixin = defaultMixin,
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
    if ((amount * atomicPerCoin).round() > state.unlockedHeatBalance) {
      throw StateError('Insufficient unlocked ΗΞΔŦ balance');
    }
    if (txFee > state.unlockedBalance) {
      throw StateError(
        'The network fee is paid in XFG: '
        '${formatXfg(txFee)} XFG must be unlocked',
      );
    }

    if (_rpcService == null) {
      throw StateError('Wallet RPC service not available');
    }
    final txHash = await _rpcService!.sendHeat(
      address: address,
      amount: (amount * atomicPerCoin).round(),
      mixin: mixin,
    );
    if (txHash.isEmpty) {
      throw StateError('Empty transaction hash');
    }
    unawaited(refreshWallet());
    return txHash;
  }

  Future<HearthEstimate> estimateMintHeat(int xfgBurned) =>
      _daemon.estimateMintHeat(xfgBurned);

  /// Burns [xfgBurned] atomic XFG for at least the [confirmed] ΗΞΔŦ. Returns
  /// the transaction id.
  Future<String> mintHeat({
    required int xfgBurned,
    required HearthEstimate confirmed,
    required String pin,
  }) async {
    if (!state.isUnlocked && !(_vault?.isUnlocked ?? false)) {
      throw StateError('Wallet is locked');
    }
    if (!await _security.verifyPIN(pin)) {
      throw StateError('Invalid PIN');
    }
    if (xfgBurned + txFee > state.unlockedBalance) {
      throw StateError('Insufficient unlocked XFG balance');
    }
    final txHash = await _daemon.mintHeat(
      xfgBurned: xfgBurned,
      confirmed: confirmed,
    );
    unawaited(refreshWallet());
    return txHash;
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
    return super.close();
  }
}
