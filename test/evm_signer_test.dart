import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/evm_rpc_pool.dart';
import 'package:fuego/services/evm_signer.dart';
import 'package:fuego/utils/evm_address.dart';
import 'package:web3dart/web3dart.dart';

const _to = '0x2222222222222222222222222222222222222222';
const _hash =
    '0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

/// Minimal JSON-RPC node: chain id, fee/gas/nonce answers, and a broadcast
/// that echoes [_hash].
class SigningNode {
  SigningNode._(this._server, {this.status = 200, this.supports1559 = true});

  final HttpServer _server;

  /// HTTP status to answer with; anything but 200 simulates a provider outage.
  final int status;

  /// Whether `eth_getBlockByNumber` carries a base fee (EIP-1559 chain).
  final bool supports1559;

  int broadcasts = 0;
  String? lastRawTransaction;

  /// Every method the node was asked for, in order.
  final List<String> calls = [];

  static Future<SigningNode> start({
    int status = 200,
    bool supports1559 = true,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final node = SigningNode._(
      server,
      status: status,
      supports1559: supports1559,
    );
    server.listen(node._handle);
    return node;
  }

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final call = jsonDecode(body) as Map<String, dynamic>;
    final method = call['method'] as String?;
    final params = (call['params'] as List<dynamic>?) ?? const [];
    calls.add(method ?? '');
    request.response.statusCode = status;
    if (status != 200) {
      request.response.write('upstream unavailable');
      await request.response.close();
      return;
    }
    Object? result;
    switch (method) {
      case 'eth_chainId':
        result = '0x1';
      case 'eth_getTransactionCount':
        result = '0x7';
      case 'eth_estimateGas':
        result = '0x5208';
      case 'eth_maxPriorityFeePerGas':
        result = '0x3b9aca00';
      case 'eth_gasPrice':
        result = '0x77359400';
      case 'eth_getBlockByNumber':
        result = {
          'timestamp': '0x0',
          if (supports1559) 'baseFeePerGas': '0x3b9aca00',
        };
      case 'eth_sendRawTransaction':
        broadcasts++;
        lastRawTransaction = params.first as String?;
        result = _hash;
      default:
        result = '0x0';
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({'jsonrpc': '2.0', 'id': call['id'], 'result': result}),
    );
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}

class FakeBridge implements ExternalSignerBridge {
  FakeBridge(this.accounts_);

  final List<String> accounts_;
  int? chainId;
  Map<String, Object?>? transaction;
  bool disconnected = false;

  @override
  String get label => 'WalletConnect';

  @override
  Future<List<String>> accounts() async => accounts_;

  @override
  Future<String> sendTransaction({
    required int chainId,
    required Map<String, Object?> transaction,
  }) async {
    this.chainId = chainId;
    this.transaction = transaction;
    return _hash;
  }

  @override
  Future<void> disconnect() async => disconnected = true;
}

/// Only what the caller knows: recipient and amount. Nonce, gas and fees are
/// the signer's job.
Transaction _bareTransfer() => Transaction(
  to: EthereumAddress.fromHex(_to),
  value: EtherAmount.inWei(BigInt.from(1000)),
);

Transaction _fundedTransfer() => Transaction(
  to: EthereumAddress.fromHex(_to),
  value: EtherAmount.inWei(BigInt.from(1000)),
  nonce: 0,
  maxGas: 21000,
  maxPriorityFeePerGas: EtherAmount.inWei(BigInt.from(1000000000)),
  maxFeePerGas: EtherAmount.inWei(BigInt.from(2000000000)),
);

void main() {
  group('LocalEvmSigner', () {
    test('derives the same address as the key', () {
      final signer = LocalEvmSigner('0' * 63 + '1');
      expect(signer.kind, EvmSignerKind.local);
      expect(signer.canSign, isTrue);
      expect(checksumEvmAddress(signer.address), signer.address);
    });

    test('rejects a malformed key', () {
      expect(
        () => LocalEvmSigner('0x1234'),
        throwsA(isA<EvmSignerException>()),
      );
    });

    test('signs locally and broadcasts one EIP-1559 transaction', () async {
      final node = await SigningNode.start();
      final pool = EvmRpcPool('eth', [node.url], chainId: 1);
      final signer = LocalEvmSigner('0' * 63 + '1');

      final hash = await signer.send(
        pool: pool,
        chainId: 1,
        transaction: _fundedTransfer(),
      );

      expect(hash, _hash);
      expect(node.broadcasts, 1);
      // Type 0x02: EIP-1559. A legacy transaction here would mean the fee
      // fields the UI showed were not the ones signed.
      expect(node.lastRawTransaction, startsWith('0x02'));
      pool.dispose();
      await node.close();
    });

    test('fills nonce, gas and both fees through the pool', () async {
      final node = await SigningNode.start();
      final pool = EvmRpcPool('eth', [node.url], chainId: 1);
      final signer = LocalEvmSigner('0' * 63 + '1');

      final hash = await signer.send(
        pool: pool,
        chainId: 1,
        transaction: _bareTransfer(),
      );

      expect(hash, _hash);
      expect(node.broadcasts, 1);
      // A transaction signed without these would carry nonce 0 and no gas
      // limit, which every node rejects.
      expect(node.calls, contains('eth_getTransactionCount'));
      expect(node.calls, contains('eth_estimateGas'));
      expect(node.calls, contains('eth_getBlockByNumber'));
      expect(node.calls, contains('eth_maxPriorityFeePerGas'));
      expect(node.lastRawTransaction, startsWith('0x02'));
      pool.dispose();
      await node.close();
    });

    test('prices a pre-1559 chain as a legacy transaction', () async {
      final node = await SigningNode.start(supports1559: false);
      final pool = EvmRpcPool('eth', [node.url], chainId: 1);
      final signer = LocalEvmSigner('0' * 63 + '1');

      await signer.send(pool: pool, chainId: 1, transaction: _bareTransfer());

      // No base fee on the block: a typed transaction would be rejected, so
      // the signer must fall back to eth_gasPrice and a legacy payload.
      expect(node.calls, contains('eth_gasPrice'));
      expect(node.lastRawTransaction, isNot(startsWith('0x02')));
      pool.dispose();
      await node.close();
    });

    test('broadcasts to the next endpoint when the first is down', () async {
      final dead = await SigningNode.start(status: 503);
      final live = await SigningNode.start();
      final pool = EvmRpcPool('eth', [dead.url, live.url], chainId: 1);
      final signer = LocalEvmSigner('0' * 63 + '1');

      final hash = await signer.send(
        pool: pool,
        chainId: 1,
        transaction: _bareTransfer(),
      );

      expect(hash, _hash);
      expect(dead.broadcasts, 0);
      expect(live.broadcasts, 1);
      pool.dispose();
      await dead.close();
      await live.close();
    });
  });

  group('WatchOnlyEvmSigner', () {
    test('refuses to send and says why', () async {
      final signer = WatchOnlyEvmSigner(_to);
      expect(signer.kind, EvmSignerKind.watchOnly);
      expect(signer.canSign, isFalse);
      await expectLater(
        signer.send(
          pool: EvmRpcPool('eth', const [], chainId: 1),
          chainId: 1,
          transaction: _fundedTransfer(),
        ),
        throwsA(isA<EvmSignerException>()),
      );
    });
  });

  group('ExternalEvmSigner', () {
    test(
      'hands the remote signer a JSON-RPC transaction, not the key',
      () async {
        final bridge = FakeBridge([_to]);
        final signer = ExternalEvmSigner(bridge: bridge, address: _to);

        final hash = await signer.send(
          pool: EvmRpcPool('eth', const [], chainId: 1),
          chainId: 42161,
          transaction: _fundedTransfer(),
        );

        expect(hash, _hash);
        expect(signer.canSign, isTrue);
        expect(signer.kind, EvmSignerKind.external);
        expect(bridge.chainId, 42161);
        expect(bridge.transaction, {
          'to': _to,
          'value': '0x3e8',
          'nonce': '0x0',
          'gas': '0x5208',
          'maxFeePerGas': '0x77359400',
          'maxPriorityFeePerGas': '0x3b9aca00',
        });
        expect(bridge.disconnected, isFalse);
        await bridge.disconnect();
        expect(bridge.disconnected, isTrue);
      },
    );
  });

  group('EIP-55 helper', () {
    test('checksums a lower-case address', () {
      expect(
        checksumEvmAddress('0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed'),
        '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed',
      );
    });

    test('rejects a wrong length or a non-hex character', () {
      expect(checksumEvmAddress('0x1234'), isNull);
      expect(checksumEvmAddress('0x${{'0' * 39}}Z'), isNull);
      expect(isValidEvmAddress('not an address'), isFalse);
    });
  });
}
