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

/// Minimal JSON-RPC node: chain id plus a broadcast that echoes [_hash].
class SigningNode {
  SigningNode._(this._server);

  final HttpServer _server;
  int broadcasts = 0;
  String? lastRawTransaction;

  static Future<SigningNode> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final node = SigningNode._(server);
    server.listen(node._handle);
    return node;
  }

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final call = jsonDecode(body) as Map<String, dynamic>;
    final method = call['method'] as String?;
    final params = (call['params'] as List<dynamic>?) ?? const [];
    Object? result;
    switch (method) {
      case 'eth_chainId':
        result = '0x1';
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
