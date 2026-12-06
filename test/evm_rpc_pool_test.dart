import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/erc20_service.dart';
import 'package:fuego/services/evm_rpc_pool.dart';
import 'package:web3dart/web3dart.dart';

const _holder = '0x1111111111111111111111111111111111111111';
const _token = '0x2222222222222222222222222222222222222222';
const _oneEth = '0xde0b6b3a7640000';

/// A JSON-RPC endpoint on loopback whose behaviour each test sets.
class FakeNode {
  FakeNode._(this._server);

  final HttpServer _server;
  int requests = 0;
  int chainId = 1;
  String balance = _oneEth;
  bool httpFailure = false;
  int httpStatus = 503;
  bool garbage = false;
  final Set<String> revertMethods = {};

  static Future<FakeNode> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final node = FakeNode._(server);
    server.listen(node._handle);
    return node;
  }

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    requests++;
    final body = await utf8.decoder.bind(request).join();
    final call = jsonDecode(body) as Map<String, dynamic>;
    final method = call['method'] as String?;
    final id = call['id'];
    final response = request.response;

    if (garbage) {
      // What a Cloudflare block page looks like: 200, not JSON.
      response.write('<html>blocked</html>');
      await response.close();
      return;
    }
    if (httpFailure) {
      // A 503 that still carries a JSON error body: the status is what makes
      // this transport trouble, not a verdict on the call.
      response.statusCode = httpStatus;
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32000, 'message': 'upstream unavailable'},
        }),
      );
      await response.close();
      return;
    }
    if (revertMethods.contains(method)) {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32000, 'message': 'execution reverted'},
        }),
      );
      await response.close();
      return;
    }

    final result = switch (method) {
      'eth_chainId' => '0x${chainId.toRadixString(16)}',
      'eth_getBalance' => balance,
      'eth_call' => '0x${'0' * 64}',
      _ => '0x0',
    };
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
    await response.close();
  }

  Future<void> close() => _server.close(force: true);
}

/// A port nothing listens on, for connection-refused failover.
Future<String> closedEndpoint() async {
  final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close(force: true);
  return 'http://127.0.0.1:$port';
}

Future<BigInt> readBalance(EvmRpcPool pool) async {
  final amount = await pool.read(
    (client) => client.getBalance(EthereumAddress.fromHex(_holder)),
  );
  return amount.getInWei;
}

void main() {
  group('EvmRpcPool failover', () {
    test('moves on when the socket is dead', () async {
      final node = await FakeNode.start();
      final pool = EvmRpcPool('eth', [
        await closedEndpoint(),
        node.url,
      ], chainId: 1);

      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      // eth_chainId, then eth_getBalance.
      expect(node.requests, 2);
      pool.dispose();
      await node.close();
    });

    test('moves on a non-2xx status even when the body is JSON-RPC', () async {
      final broken = await FakeNode.start()
        ..httpFailure = true;
      final node = await FakeNode.start();
      final pool = EvmRpcPool('eth', [broken.url, node.url], chainId: 1);

      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      expect(broken.requests, 1);
      expect(node.requests, 2);
      pool.dispose();
      await broken.close();
      await node.close();
    });

    test('moves on a body that is not JSON-RPC', () async {
      final blocked = await FakeNode.start()
        ..garbage = true;
      final node = await FakeNode.start();
      final pool = EvmRpcPool('eth', [blocked.url, node.url], chainId: 1);

      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      pool.dispose();
      await blocked.close();
      await node.close();
    });
  });

  group('EvmRpcPool cooldown', () {
    test('skips a failed endpoint until the cooldown expires', () async {
      final failed = await FakeNode.start()
        ..httpFailure = true;
      final node = await FakeNode.start();
      var now = DateTime.utc(2026, 12, 6, 12);
      final pool = EvmRpcPool(
        'eth',
        [failed.url, node.url],
        chainId: 1,
        cooldown: const Duration(seconds: 60),
        clock: () => now,
      );

      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      final attempts = failed.requests;

      // Still cooling down: not touched again, no timeout paid.
      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      expect(failed.requests, attempts);

      // Recovered and out of cooldown: tried first again.
      failed.httpFailure = false;
      now = now.add(const Duration(seconds: 61));
      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      expect(failed.requests, greaterThan(attempts));
      pool.dispose();
      await failed.close();
      await node.close();
    });
  });

  group('EvmRpcPool chain identity', () {
    test('rejects an endpoint answering another chain id', () async {
      final wrong = await FakeNode.start()
        ..chainId = 999;
      final node = await FakeNode.start();
      final pool = EvmRpcPool('eth', [wrong.url, node.url], chainId: 1);

      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      expect(pool.live, [node.url]);

      // Rejected for the session, not merely cooling down.
      final attempts = wrong.requests;
      expect(await readBalance(pool), BigInt.parse('1000000000000000000'));
      expect(wrong.requests, attempts);
      pool.dispose();
      await wrong.close();
      await node.close();
    });

    test(
      'reports unavailable when the only endpoint is the wrong chain',
      () async {
        final wrong = await FakeNode.start()
          ..chainId = 1337;
        final pool = EvmRpcPool('eth', [wrong.url], chainId: 1);

        await expectLater(readBalance(pool), throwsA(isA<EvmRpcUnavailable>()));
        pool.dispose();
        await wrong.close();
      },
    );

    test('drops plain http endpoints that are not loopback', () {
      final pool = EvmRpcPool('eth', [
        'http://rpc.example.com',
        'https://rpc.example.com',
        'http://127.0.0.1:8545',
      ]);

      expect(pool.urls, ['https://rpc.example.com', 'http://127.0.0.1:8545']);
      pool.dispose();
    });
  });

  group('EvmRpcPool reverts', () {
    test('surfaces a revert without asking the next endpoint', () async {
      final reverting = await FakeNode.start()
        ..revertMethods.add('eth_call');
      final node = await FakeNode.start();
      final pool = EvmRpcPool('eth', [reverting.url, node.url], chainId: 1);

      await expectLater(
        pool.read(
          (client) => client.makeRPCCall<String>('eth_call', [
            {'to': _token, 'data': '0x'},
            'latest',
          ]),
        ),
        throwsA(isA<EvmRpcRejected>()),
      );
      expect(node.requests, 0);
      // The endpoint answered, so it is not marked down either.
      expect(pool.live, [reverting.url, node.url]);
      pool.dispose();
      await reverting.close();
      await node.close();
    });

    test(
      'reports unavailable only when every endpoint fails transport',
      () async {
        final first = await FakeNode.start()
          ..httpFailure = true;
        final second = await FakeNode.start()
          ..garbage = true;
        final pool = EvmRpcPool('eth', [first.url, second.url], chainId: 1);

        await expectLater(readBalance(pool), throwsA(isA<EvmRpcUnavailable>()));
        pool.dispose();
        await first.close();
        await second.close();
      },
    );
  });

  group('Erc20Service eth_call', () {
    test('fails over a 503 but not a revert', () async {
      final broken = await FakeNode.start()
        ..httpFailure = true;
      final node = await FakeNode.start();
      final service = Erc20Service(
        rpcUrls: {'eth': broken.url},
        rpcLists: {
          'eth': [broken.url, node.url],
        },
      );

      expect(
        await service.balanceOf(
          chainKey: 'eth',
          tokenAddress: _token,
          holderAddress: _holder,
        ),
        BigInt.zero,
      );
      expect(node.requests, 1);

      final reverting = await FakeNode.start()
        ..revertMethods.add('eth_call');
      final untouched = await FakeNode.start();
      final revertService = Erc20Service(
        rpcUrls: {'eth': reverting.url},
        rpcLists: {
          'eth': [reverting.url, untouched.url],
        },
      );
      await expectLater(
        revertService.balanceOf(
          chainKey: 'eth',
          tokenAddress: _token,
          holderAddress: _holder,
        ),
        throwsA(isA<EvmRpcRejected>()),
      );
      expect(untouched.requests, 0);

      service.dispose();
      revertService.dispose();
      await broken.close();
      await node.close();
      await reverting.close();
      await untouched.close();
    });
  });
}
