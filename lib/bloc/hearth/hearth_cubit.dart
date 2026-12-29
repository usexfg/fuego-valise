import 'dart:async';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../core/constants.dart';
import '../../models/hearth_estimate.dart';
import '../../models/hearth_orders.dart';
import '../../models/heat_amm.dart';
import '../../models/network_config.dart';
import '../../services/fuego_daemon_client.dart';

enum OrderType { market, limit }

class HearthState {
  final bool isLoading;
  final PoolInfo? pool;

  /// USD per HEAT as the daemon reports it. Null leaves dollar figures blank.
  final double? heatUsd;
  final HearthQuote? quote;
  final bool isQuoting;
  final OrderBookState? orderBookState;

  /// Null until walletd has answered for an open wallet.
  final List<MyLimitOrder>? myOrders;

  /// Null until walletd has answered for an open wallet.
  final List<UnminedTransaction>? unmined;
  final OrderType orderType;

  /// Next block number; null when the chain has not reported one.
  final int? height;
  final int activationHeight;
  final String? error;

  const HearthState({
    this.isLoading = false,
    this.pool,
    this.heatUsd,
    this.quote,
    this.isQuoting = false,
    this.orderBookState,
    this.myOrders,
    this.unmined,
    this.orderType = OrderType.market,
    this.height,
    this.activationHeight = heatLaunchHeight,
    this.error,
  });

  bool get tradingOpen => height != null && height! >= activationHeight;

  HearthState copyWith({
    bool? isLoading,
    PoolInfo? pool,
    double? heatUsd,
    bool? isQuoting,
    OrderBookState? orderBookState,
    List<MyLimitOrder>? myOrders,
    OrderType? orderType,
    String? error,
  }) => HearthState(
    isLoading: isLoading ?? this.isLoading,
    pool: pool ?? this.pool,
    heatUsd: heatUsd ?? this.heatUsd,
    quote: quote,
    isQuoting: isQuoting ?? this.isQuoting,
    orderBookState: orderBookState ?? this.orderBookState,
    myOrders: myOrders ?? this.myOrders,
    unmined: unmined,
    orderType: orderType ?? this.orderType,
    height: height,
    activationHeight: activationHeight,
    error: error,
  );

  HearthState withQuote(HearthQuote? next) => HearthState(
    isLoading: isLoading,
    pool: pool,
    heatUsd: heatUsd,
    quote: next,
    orderBookState: orderBookState,
    myOrders: myOrders,
    unmined: unmined,
    orderType: orderType,
    height: height,
    activationHeight: activationHeight,
  );

  /// The book, orders and height as last read: a failed read clears them.
  HearthState withChain({
    required int? height,
    required int activationHeight,
    required OrderBookState? orderBookState,
    required List<MyLimitOrder>? myOrders,
    required List<UnminedTransaction>? unmined,
  }) => HearthState(
    isLoading: isLoading,
    pool: pool,
    heatUsd: heatUsd,
    quote: quote,
    isQuoting: isQuoting,
    orderBookState: orderBookState,
    myOrders: myOrders,
    unmined: unmined,
    orderType: orderType,
    height: height,
    activationHeight: activationHeight,
    error: error,
  );
}

class HearthCubit extends Cubit<HearthState> {
  final FuegoDaemonClient _daemon;
  final DateTime Function() _now;
  Timer? _quoteExpiry;
  int _quoteRequest = 0;

  HearthCubit(this._daemon, {DateTime Function()? now})
    : _now = now ?? DateTime.now,
      super(const HearthState());

  int get _activationHeight => _daemon.networkConfig.type == NetworkType.testnet
      ? testnetHeatLaunchHeight
      : heatLaunchHeight;

  Future<void> loadPool() async {
    dropQuote();
    emit(state.copyWith(isLoading: true));
    try {
      final chain = _readChain();
      final heatUsdReply = _orNull(_daemon.getHeatUsd);
      final pool = await _daemon.getPoolInfo();
      final heatUsd = await heatUsdReply;
      await chain;
      emit(state.copyWith(isLoading: false, pool: pool, heatUsd: heatUsd));
    } catch (e) {
      emit(state.copyWith(isLoading: false, error: e.toString()));
    }
  }

  /// Re-reads everything a trade changes, leaving the screen in place.
  Future<void> refresh() async {
    final chain = _readChain();
    final pool = await _orNull(_daemon.getPoolInfo);
    await chain;
    if (!isClosed) emit(state.copyWith(pool: pool));
  }

  Future<void> _readChain() async {
    final height = _orNull(_daemon.getNetworkHeight);
    final book = _orNull(_daemon.getOrderbookState);
    final orders = _orNull(_daemon.getMyLimitOrders);
    final unmined = _orNull(_daemon.getUnminedTransactions);
    final next = (await height, await book, await orders, await unmined);
    if (isClosed) return;
    emit(
      state.withChain(
        height: next.$1,
        activationHeight: _activationHeight,
        orderBookState: next.$2,
        myOrders: next.$3,
        unmined: next.$4,
      ),
    );
  }

  static Future<T?> _orNull<T>(Future<T?> Function() request) async {
    try {
      return await request();
    } on Object {
      return null;
    }
  }

  void setOrderType(OrderType type) {
    dropQuote();
    emit(state.copyWith(orderType: type));
  }

  /// Forgets the shown quote and any reply still on its way.
  void dropQuote() {
    _quoteRequest++;
    _quoteExpiry?.cancel();
    if (state.quote != null || state.isQuoting) emit(state.withQuote(null));
  }

  Future<void> getQuote({required bool sellXfg, required int amount}) async {
    dropQuote();
    final request = _quoteRequest;
    emit(state.copyWith(isQuoting: true));
    try {
      final quote = await _daemon.getAmmQuote(sellXfg: sellXfg, amount: amount);
      if (isClosed || request != _quoteRequest) return;
      emit(state.withQuote(quote));
      _quoteExpiry = Timer(HearthQuote.lifetime, dropQuote);
    } catch (e) {
      if (isClosed || request != _quoteRequest) return;
      emit(state.copyWith(isQuoting: false, error: e.toString()));
    }
  }

  /// Sends exactly the trade [quote] priced, while it is still fresh.
  Future<String> executeSwap(HearthQuote quote) {
    if (_now().difference(quote.fetchedAt) >= HearthQuote.lifetime) {
      throw DaemonException('Quote expired. Fetch a new one.');
    }
    return _send(
      _daemon.swap(
        sellXfg: quote.sellXfg,
        inputAmount: quote.input,
        minOutput: quote.minOutput,
        acceptSingleNode: quote.checked.singleNode,
      ),
    );
  }

  Future<String> placeSellOrder({required int amount, required String price}) =>
      _send(_daemon.placeSellOrder(amount: amount, price: price));

  Future<String> cancelLimitOrder(String orderId) =>
      _send(_daemon.cancelLimitOrder(orderId));

  Future<String> withdrawLimitOrder(String orderId) =>
      _send(_daemon.withdrawLimitOrder(orderId));

  Future<String> releaseTransaction(String txHash) =>
      _send(_daemon.releaseTransaction(txHash));

  Future<HearthEstimate> estimateAddLiquidity({
    required int xfgAmount,
    required int heatAmount,
  }) => _daemon.estimateAddLiquidity(
    xfgAmount: xfgAmount,
    heatAmount: heatAmount,
  );

  Future<String> addLiquidity({
    required int xfgAmount,
    required int heatAmount,
    required HearthEstimate confirmed,
  }) => _send(
    _daemon.addLiquidity(
      xfgAmount: xfgAmount,
      heatAmount: heatAmount,
      confirmed: confirmed,
    ),
  );

  Future<HearthEstimate> estimateRemoveLiquidity(int shares) =>
      _daemon.estimateRemoveLiquidity(shares);

  Future<String> removeLiquidity({
    required int shares,
    required int minXfg,
    required int minHeat,
    required bool acceptSingleNode,
  }) => _send(
    _daemon.removeLiquidity(
      shares: shares,
      minXfg: minXfg,
      minHeat: minHeat,
      acceptSingleNode: acceptSingleNode,
    ),
  );

  /// The transaction id of a sent action.
  Future<String> _send(Future<Map<String, dynamic>> action) async {
    final result = await action;
    final txHash = result['txHash'] ?? result['tx_hash'];
    if (txHash is! String) {
      throw DaemonException('walletd returned no transaction id');
    }
    dropQuote();
    unawaited(refresh());
    return txHash;
  }

  @override
  Future<void> close() {
    _quoteExpiry?.cancel();
    return super.close();
  }
}
