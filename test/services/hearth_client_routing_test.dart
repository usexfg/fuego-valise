import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/hearth_estimate.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/services/fuego_daemon_client.dart';
import 'package:fuego/services/walletd_auth.dart';

class _Server {
  final HttpServer _server;
  final requests = <({String path, String? authorization, String body})>[];

  _Server._(this._server) {
    _server.listen((request) async {
      final body = await utf8.decodeStream(request);
      requests.add((
        path: request.uri.toString(),
        authorization: request.headers.value('authorization'),
        body: body,
      ));
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'status': 'OK',
          'expected_output': 1,
          'fee': 0,
          'price_impact_bps': 0,
          'orders': <Object>[],
          'result': {
            'amount': 1,
            'otherNodes': 0,
            'singleNode': true,
            'orders': <Object>[],
            'transactions': <Object>[],
          },
        }),
      );
      await request.response.close();
    });
  }

  static Future<_Server> start() async =>
      _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  int get port => _server.port;
  Future<void> stop() => _server.close(force: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('trades and quotes go to the local walletd, never the chain', () async {
    await WalletdAuth.load();
    final chain = await _Server.start();
    final walletd = await _Server.start();
    addTearDown(chain.stop);
    addTearDown(walletd.stop);
    final client = FuegoDaemonClient(
      host: '127.0.0.1',
      networkConfig: NetworkConfig.mainnet,
      walletPort: walletd.port,
    )..updateNode('127.0.0.1', port: chain.port);

    await client.getAmmQuote(sellXfg: true, amount: 70000000);
    await client.getOrderbookState();
    await client.swap(
      sellXfg: true,
      inputAmount: 70000000,
      minOutput: 9,
      acceptSingleNode: true,
    );
    await client.placeSellOrder(amount: 7, price: '0.125');
    await client.addLiquidity(
      xfgAmount: 1,
      heatAmount: 2,
      confirmed: const HearthEstimate(
        amount: 3,
        otherNodes: 0,
        singleNode: true,
      ),
    );
    await client.removeLiquidity(
      shares: 1,
      minXfg: 2,
      minHeat: 3,
      acceptSingleNode: true,
    );
    await client.cancelLimitOrder('ab');
    await client.withdrawLimitOrder('ab');
    await client.getMyLimitOrders();
    await client.getUnminedTransactions();
    await client.releaseTransaction('cd');

    expect(chain.requests, isEmpty);
    expect(walletd.requests.map((r) => r.path), [
      '/json_rpc',
      '/amm_quote',
      '/get_limit_orders',
      ...List.filled(9, '/json_rpc'),
    ]);
    for (final request in walletd.requests) {
      expect(request.authorization, 'Bearer ${WalletdAuth.token}');
    }
    final calls = {
      for (final request in walletd.requests)
        if (request.path == '/json_rpc')
          (jsonDecode(request.body) as Map)['method']:
              (jsonDecode(request.body) as Map)['params'] as Map,
    };
    for (final method in ['swap', 'add_liq', 'remove_liq']) {
      expect(calls[method]!['accept_single_node'], isTrue, reason: method);
    }
    expect(calls['estimate_swap'], {
      'sells_xfg': true,
      'input_amount': 70000000,
    });
    expect(calls['add_liq'], {
      'xfg_amount': 1,
      'heat_amount': 2,
      'min_shares': 3,
      'accept_single_node': true,
    });
    expect(jsonDecode(walletd.requests[1].body), {
      'input_amount': 70000000,
      'direction': 0,
    });
  });

  test(
    'walletd gets the token for node figures, a remote node never',
    () async {
      await WalletdAuth.load();
      final walletd = await _Server.start();
      addTearDown(walletd.stop);
      final client = FuegoDaemonClient()
        ..updateNode('127.0.0.1', port: walletd.port);
      await client.getHeatMetrics();
      expect(
        walletd.requests.single.authorization,
        'Bearer ${WalletdAuth.token}',
      );
      expect(WalletdAuth.headersForHost('207.244.247.64'), isEmpty);
    },
  );
}
