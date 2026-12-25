import 'dart:convert';
import 'package:dio/dio.dart';
import '../models/network_config.dart';
import '../models/heat_amm.dart';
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

  /// Mint ΗΞΔŦ by burning XFG. Amount in atomic units.
  Future<Map<String, dynamic>> mintHeat(int xfgAmount) async {
    return _walletRpc('mint_heat', {'amount': xfgAmount});
  }

  // ── Hearth AMM ──

  /// Get a swap quote from the Hearth AMM
  Future<AmmQuote> getAmmQuote({
    required bool sellXfg,
    required String amount,
  }) async {
    final result = await _walletPost('/amm_quote', {
      'input_amount': int.tryParse(amount) ?? 0,
      'direction': sellXfg ? 0 : 1,
    });
    return AmmQuote.fromJson(result);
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
    required String inputAmount,
    required String minOutput,
  }) async {
    return _walletRpc('swap', {
      'direction': sellXfg ? 'xfg_to_heat' : 'heat_to_xfg',
      'input_amount': inputAmount,
      'min_output': minOutput,
    });
  }

  /// Add liquidity to the Hearth AMM pool
  Future<Map<String, dynamic>> addLiquidity({
    required String xfgAmount,
    required String heatAmount,
  }) async {
    return _walletRpc('add_liq', {
      'xfg_amount': xfgAmount,
      'heat_amount': heatAmount,
    });
  }

  /// Remove liquidity from the Hearth AMM pool
  Future<Map<String, dynamic>> removeLiquidity({
    required String shares,
    required String minXfg,
    required String minHeat,
  }) async {
    return _walletRpc('remove_liq', {
      'shares': shares,
      'min_xfg': minXfg,
      'min_heat': minHeat,
    });
  }

  /// Place a limit order on the Hearth orderbook
  Future<Map<String, dynamic>> placeLimitOrder({
    required bool sellXfg,
    required String amount,
    required String price,
  }) async {
    return _walletRpc('place_limit_order', {
      'side': sellXfg ? 'sell' : 'buy',
      'asset': 'XFG',
      'amount': amount,
      'price': price,
    });
  }

  Future<Map<String, dynamic>> cancelLimitOrder(String orderId) =>
      _walletRpc('cancel_limit_order', {'order_id': orderId});

  Future<Map<String, dynamic>> withdrawLimitOrder(String orderId) =>
      _walletRpc('withdraw_limit_order', {'order_id': orderId});

  Future<List<Map<String, dynamic>>> getMyLimitOrders() async {
    final result = await _walletRpc('get_my_limit_orders', {});
    final orders = result['orders'];
    if (orders is! List) throw DaemonException('order list missing');
    return orders.cast<Map<String, dynamic>>();
  }

  /// Get orderbook depth from fuegod
  Future<OrderBookState> getOrderbookState({int depth = 20}) async {
    final result = await _daemonGet(
      '/getorderbook',
      queryParameters: {'pair': 0, 'depth': depth},
    );
    return OrderBookState.fromJson(result);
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
    });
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
    Map<String, dynamic> body,
  ) async {
    try {
      final response = await _dio.post(
        'http://127.0.0.1:$walletPort$path',
        data: json.encode(body),
        options: Options(
          headers: WalletdAuth.headers(),
          followRedirects: false,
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
