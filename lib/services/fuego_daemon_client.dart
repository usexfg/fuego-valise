import 'dart:convert';
import 'package:dio/dio.dart';
import '../models/network_config.dart';
import '../models/heat_amm.dart';
import '../core/constants.dart';
import '../models/hearth_estimate.dart';
import '../models/hearth_orders.dart';
import '../models/portfolio.dart' show FuegoPrice;
import 'walletd_auth.dart';

class FuegoDaemonClient {
  final Dio _dio;
  String _baseUrl;
  NetworkConfig _networkConfig;

  /// Local fuego_walletd port; everything that spends or prices a trade goes there.
  int walletPort;

  FuegoDaemonClient({
    String host = 'localhost',
    NetworkConfig? networkConfig,
    this.walletPort = 18189,
  }) : _networkConfig = networkConfig ?? NetworkConfig.mainnet,
       _baseUrl =
           'http://$host:${networkConfig?.daemonRpcPort ?? NetworkConfig.mainnet.daemonRpcPort}',
       _dio = Dio(
         BaseOptions(
           connectTimeout: const Duration(seconds: 30),
           receiveTimeout: const Duration(seconds: 30),
           headers: {'Content-Type': 'application/json'},
         ),
       );

  NetworkConfig get networkConfig => _networkConfig;

  void updateNode(String host, {int? port}) {
    _baseUrl = 'http://$host:${port ?? _networkConfig.daemonRpcPort}';
  }

  // ── ΗΞΔŦ Stablecoin ──

  /// Get ΗΞΔŦ metrics: supply, redemption price, treasury, CD yield
  Future<HeatMetrics> getHeatMetrics() async {
    final result = await _daemonGet('/heat_metrics');
    return HeatMetrics.fromJson(result);
  }

  // ── Hearth AMM ──

  /// Get a swap quote from the Hearth AMM
  Future<HearthQuote> getAmmQuote({
    required bool sellXfg,
    required int amount,
  }) async {
    final checked = HearthEstimate.fromReply(
      await _walletRpc('estimate_swap', {
        'sells_xfg': sellXfg,
        'input_amount': amount,
      }),
    );
    final reply = await _walletPost('/amm_quote', {
      'input_amount': amount,
      'direction': sellXfg ? 0 : 1,
    });
    if (reply['status'] != 'OK') {
      throw DaemonException(
        'quote refused: ${reply['status'] ?? reply['error']}',
      );
    }
    return HearthQuote.fromReply(
      reply,
      sellXfg: sellXfg,
      input: amount,
      checked: checked,
      fetchedAt: DateTime.now(),
    );
  }

  /// Get pool information: reserves, spot price, total LP shares
  Future<PoolInfo> getPoolInfo() async {
    final result = await _daemonGet('/amm_pool_info');
    return PoolInfo.fromJson(result);
  }

  /// USD per HEAT from the daemon, or null when it reports none.
  Future<double?> getHeatUsd() async {
    final price = FuegoPrice.fromJson(await _daemonGet('/get_fuego_price'));
    return price.heatPegUsd > 0 ? price.heatPegUsd : null;
  }

  /// Execute a swap on the Hearth AMM
  Future<Map<String, dynamic>> swap({
    required bool sellXfg,
    required int inputAmount,
    required int minOutput,
    required bool acceptSingleNode,
  }) => _walletRpc('swap', {
    'direction': sellXfg ? 'xfg_to_heat' : 'heat_to_xfg',
    'input_amount': inputAmount,
    'min_output': minOutput,
    'accept_single_node': acceptSingleNode,
  });

  /// LP shares the deposit earns now, checked against other nodes.
  Future<HearthEstimate> estimateAddLiquidity({
    required int xfgAmount,
    required int heatAmount,
  }) async => HearthEstimate.fromReply(
    await _walletRpc('estimate_add_liq', {
      'xfg_amount': xfgAmount,
      'heat_amount': heatAmount,
    }),
  );

  /// Add liquidity to the Hearth AMM pool for at least the [confirmed] shares.
  Future<Map<String, dynamic>> addLiquidity({
    required int xfgAmount,
    required int heatAmount,
    required HearthEstimate confirmed,
  }) => _walletRpc('add_liq', {
    'xfg_amount': xfgAmount,
    'heat_amount': heatAmount,
    'min_shares': confirmed.amount,
    'accept_single_node': confirmed.singleNode,
  });

  /// XFG that [shares] withdraw now, before the fee, checked against other nodes.
  Future<HearthEstimate> estimateRemoveLiquidity(int shares) async =>
      HearthEstimate.fromReply(
        await _walletRpc('estimate_remove_liq', {'shares': shares}),
      );

  /// Remove liquidity from the Hearth AMM pool
  Future<Map<String, dynamic>> removeLiquidity({
    required int shares,
    required int minXfg,
    required int minHeat,
    required bool acceptSingleNode,
  }) => _walletRpc('remove_liq', {
    'shares': shares,
    'min_xfg': minXfg,
    'min_heat': minHeat,
    'accept_single_node': acceptSingleNode,
  });

  /// Escrow XFG in a sell order; [price] is the typed decimal HEAT per XFG.
  Future<Map<String, dynamic>> placeSellOrder({
    required int amount,
    required String price,
  }) => _walletRpc('place_limit_order', {
    'side': 'sell',
    'amount': amount,
    'price': price,
  });

  Future<Map<String, dynamic>> cancelLimitOrder(String orderId) =>
      _walletRpc('cancel_limit_order', {'order_id': orderId});

  Future<Map<String, dynamic>> withdrawLimitOrder(String orderId) =>
      _walletRpc('withdraw_limit_order', {'order_id': orderId});

  Future<List<MyLimitOrder>> getMyLimitOrders() async {
    final result = await _walletRpc('get_my_limit_orders', {});
    final orders = result['orders'];
    if (orders is! List) throw DaemonException('order list missing');
    return [
      for (final order in orders.cast<Map<String, dynamic>>())
        MyLimitOrder.fromJson(order),
    ];
  }

  Future<List<UnminedTransaction>> getUnminedTransactions() async {
    final result = await _walletRpc('get_unmined_transactions', {});
    final transactions = result['transactions'];
    if (transactions is! List) {
      throw DaemonException('transaction list missing');
    }
    return [
      for (final transaction in transactions.cast<Map<String, dynamic>>())
        UnminedTransaction.fromJson(transaction),
    ];
  }

  Future<Map<String, dynamic>> releaseTransaction(String txHash) =>
      _walletRpc('release_transaction', {'tx_hash': txHash});

  /// Price levels of the resting Hearth limit orders.
  Future<OrderBookState> getOrderbookState() async {
    final reply = await _walletPost('/get_limit_orders', {
      'active_only': true,
      'limit': 0,
      'offset': 0,
    });
    if (reply['status'] != 'OK') {
      throw DaemonException('order book refused: ${reply['status']}');
    }
    return orderBookFromReply(reply);
  }

  /// Number of the next block, which is what activation rules are checked on.
  Future<int> getNetworkHeight() async {
    final height = (await _daemonGet('/getinfo'))['height'];
    if (height is! int) throw DaemonException('height missing');
    return height;
  }

  // ── Mining ──
  // (Mining methods are in FuegoRPCService which already uses daemon RPC)

  // ── Private helpers ──

  Future<Map<String, dynamic>> _walletRpc(
    String method,
    Map<String, dynamic> params,
  ) async {
    final data = await _walletPost('/json_rpc', {
      'jsonrpc': '2.0',
      'id': DateTime.now().millisecondsSinceEpoch,
      'method': method,
      'params': params,
    }, receiveTimeout: walletdSpendTimeout);
    final error = data['error'];
    if (error != null) {
      throw DaemonException(
        error is Map ? '${error['message']}' : error.toString(),
      );
    }
    final result = data['result'];
    if (result is! Map<String, dynamic>) {
      throw DaemonException('walletd returned no result for $method');
    }
    return result;
  }

  /// POSTs to the local walletd, the only place the bearer token may go.
  Future<Map<String, dynamic>> _walletPost(
    String path,
    Map<String, dynamic> body, {
    Duration? receiveTimeout,
  }) async {
    try {
      final response = await _dio.post(
        'http://127.0.0.1:$walletPort$path',
        data: json.encode(body),
        options: Options(
          headers: WalletdAuth.headers(),
          followRedirects: false,
          receiveTimeout: receiveTimeout,
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw DaemonException('Wallet request $path failed: ${e.message}');
    }
  }

  Future<Map<String, dynamic>> _daemonGet(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    try {
      final response = await _dio.get(
        '$_baseUrl$path',
        queryParameters: queryParameters,
        options: Options(
          headers: WalletdAuth.headersForHost(Uri.parse(_baseUrl).host),
          followRedirects: false,
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (e) {
      throw DaemonException('Daemon GET $path failed: ${e.message}');
    }
  }

  Future<bool> testConnection() async {
    try {
      await _daemonGet('/getinfo');
      return true;
    } catch (_) {
      return false;
    }
  }

  void dispose() => _dio.close();
}

class DaemonException implements Exception {
  final String message;
  DaemonException(this.message);
  @override
  String toString() => 'DaemonException: $message';
}
