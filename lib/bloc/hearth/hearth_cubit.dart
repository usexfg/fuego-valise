import 'dart:async';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../models/heat_amm.dart';
import '../../services/fuego_daemon_client.dart';

enum OrderType { market, limit }

class HearthState {
  final bool isLoading;
  final bool isConnected;
  final DateTime? lastUpdatedAt;
  final PoolInfo? pool;
  final AmmQuote? quote;
  final OrderBookState? orderBookState;
  final OrderType orderType;
  final String? error;
  final String? lastResult;

  const HearthState({
    this.isLoading = false,
    this.isConnected = false,
    this.lastUpdatedAt,
    this.pool,
    this.quote,
    this.orderBookState,
    this.orderType = OrderType.market,
    this.error,
    this.lastResult,
  });

  HearthState copyWith({
    bool? isLoading,
    bool? isConnected,
    DateTime? lastUpdatedAt,
    PoolInfo? pool,
    AmmQuote? quote,
    bool clearQuote = false,
    OrderBookState? orderBookState,
    OrderType? orderType,
    String? error,
    String? lastResult,
  }) => HearthState(
    isLoading: isLoading ?? this.isLoading,
    isConnected: isConnected ?? this.isConnected,
    lastUpdatedAt: lastUpdatedAt ?? this.lastUpdatedAt,
    pool: pool ?? this.pool,
    quote: clearQuote ? null : (quote ?? this.quote),
    orderBookState: orderBookState ?? this.orderBookState,
    orderType: orderType ?? this.orderType,
    error: error,
    lastResult: lastResult,
  );
}

class HearthCubit extends Cubit<HearthState> {
  final FuegoDaemonClient _daemon;

  HearthCubit(this._daemon) : super(const HearthState());

  void clearError() {
    if (state.error != null) {
      emit(state.copyWith(error: null, lastResult: state.lastResult));
    }
  }

  Future<void> loadPool() async {
    emit(state.copyWith(isLoading: true, error: null));
    try {
      final pool = await _daemon.getPoolInfo();
      final orderbookState = await _daemon.getOrderbookState();
      emit(
        state.copyWith(
          isLoading: false,
          isConnected: true,
          lastUpdatedAt: DateTime.now(),
          pool: pool,
          orderBookState: orderbookState,
          error: null,
        ),
      );
    } catch (e) {
      emit(
        state.copyWith(
          isLoading: false,
          isConnected: false,
          error: e.toString(),
        ),
      );
    }
  }

  void setOrderType(OrderType type) {
    emit(state.copyWith(orderType: type, clearQuote: true, error: null));
  }

  Future<void> getQuote({required bool sellXfg, required String amount}) async {
    try {
      final quote = await _daemon.getAmmQuote(sellXfg: sellXfg, amount: amount);
      emit(state.copyWith(quote: quote, error: null));
    } catch (e) {
      emit(state.copyWith(error: e.toString()));
    }
  }

  Future<Map<String, dynamic>> executeSwap({
    required bool sellXfg,
    required String inputAmount,
    required String minOutput,
  }) async {
    try {
      final res = await _daemon.swap(
        sellXfg: sellXfg,
        inputAmount: inputAmount,
        minOutput: minOutput,
      );
      emit(
        state.copyWith(
          clearQuote: true,
          error: null,
          lastResult: 'Swap submitted',
        ),
      );
      return res;
    } catch (e) {
      emit(state.copyWith(error: e.toString()));
      rethrow;
    }
  }

  Future<Map<String, dynamic>> placeLimitOrder({
    required bool sellXfg,
    required String amount,
    required String price,
  }) async {
    try {
      final res = await _daemon.placeLimitOrder(
        sellXfg: sellXfg,
        amount: amount,
        price: price,
      );
      emit(state.copyWith(error: null, lastResult: 'Limit order submitted'));
      return res;
    } catch (e) {
      emit(state.copyWith(error: e.toString()));
      rethrow;
    }
  }

  Future<Map<String, dynamic>> addLiquidity({
    required String xfgAmount,
    required String heatAmount,
  }) async {
    try {
      final res = await _daemon.addLiquidity(
        xfgAmount: xfgAmount,
        heatAmount: heatAmount,
      );
      emit(state.copyWith(error: null, lastResult: 'Liquidity added'));
      return res;
    } catch (e) {
      emit(state.copyWith(error: e.toString()));
      rethrow;
    }
  }

  Future<Map<String, dynamic>> removeLiquidity({
    required String shares,
    required String minXfg,
    required String minHeat,
  }) async {
    try {
      final res = await _daemon.removeLiquidity(
        shares: shares,
        minXfg: minXfg,
        minHeat: minHeat,
      );
      emit(state.copyWith(error: null, lastResult: 'Liquidity withdrawn'));
      return res;
    } catch (e) {
      emit(state.copyWith(error: e.toString()));
      rethrow;
    }
  }
}
