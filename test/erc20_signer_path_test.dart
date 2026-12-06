import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/erc20_service.dart';
import 'package:fuego/services/evm_signer.dart';
import 'package:fuego/services/evm_tx_journal.dart';

const _tokenAddress = '0x2222222222222222222222222222222222222222';
const _recipient = '0x3333333333333333333333333333333333333333';
const _watchAddress = '0x4444444444444444444444444444444444444444';
const _localKey =
    '1111111111111111111111111111111111111111111111111111111111111111';
const _broadcastHash =
    '0xabababababababababababababababababababababababababababababababab';

/// A loopback JSON-RPC node that answers everything a transfer needs to be
/// signed and read back, and records what it was asked.
///
/// The methods listed are deliberately broader than one signing strategy: the
/// signer may fill the nonce, gas and fees itself or leave them to web3dart,
/// and it may prefer a legacy gas price or EIP-1559 fees. The test asserts on
/// outcomes (a hash came back, a raw transaction arrived), not on that choice.
class _FakeNode {
  _FakeNode._(this._server);

  final HttpServer _server;
  final List<String> methods = [];
  final List<String> rawTransactions = [];

  static Future<_FakeNode> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final node = _FakeNode._(server);
    server.listen(node._handle);
    return node;
  }

  String get url => 'http://127.0.0.1:${_server.port}';

  int get requests => methods.length;

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final call = jsonDecode(body) as Map<String, dynamic>;
    final method = call['method'] as String? ?? '';
    final params = (call['params'] as List<dynamic>?) ?? const [];
    methods.add(method);
    if (method == 'eth_sendRawTransaction' && params.isNotEmpty) {
      rawTransactions.add(params.first.toString());
    }
    final result = switch (method) {
      'eth_chainId' => '0x1',
      'eth_blockNumber' => '0x1',
      'eth_getTransactionCount' => '0x0',
      'eth_estimateGas' => '0x5208',
      'eth_gasPrice' => '0x3b9aca00',
      'eth_maxPriorityFeePerGas' => '0x3b9aca00',
      'eth_sendRawTransaction' => _broadcastHash,
      'eth_sendTransaction' => _broadcastHash,
      'eth_call' => '0x${'0' * 64}',
      'eth_feeHistory' => {
        'oldestBlock': '0x1',
        'baseFeePerGas': ['0x3b9aca00', '0x3b9aca00'],
        'gasUsedRatio': [0.5],
        'reward': [
          ['0x3b9aca00'],
        ],
      },
      'eth_getBlockByNumber' => _block,
      _ => '0x0',
    };
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({'jsonrpc': '2.0', 'id': call['id'], 'result': result}),
    );
    await request.response.close();
  }

  /// A latest-block response, in the shape `eth_getBlockByNumber` returns.
  /// Only reached when a signer asks the node for its base fee.
  static final Map<String, Object?> _block = {
    'number': '0x1',
    'hash': '0x${'01' * 32}',
    'parentHash': '0x${'02' * 32}',
    'nonce': '0x0000000000000000',
    'sha3Uncles': '0x${'03' * 32}',
    'logsBloom': '0x${'00' * 256}',
    'transactionsRoot': '0x${'04' * 32}',
    'stateRoot': '0x${'05' * 32}',
    'receiptsRoot': '0x${'06' * 32}',
    'miner': '0x${'00' * 20}',
    'difficulty': '0x0',
    'totalDifficulty': '0x0',
    'extraData': '0x',
    'size': '0x1',
    'gasLimit': '0x1c9c380',
    'gasUsed': '0x0',
    'timestamp': '0x1',
    'transactions': <Object>[],
    'uncles': <Object>[],
    'baseFeePerGas': '0x3b9aca00',
    'mixHash': '0x${'07' * 32}',
  };

  Future<void> close() => _server.close(force: true);
}

/// A WalletConnect-or-hardware stand-in that records what it was asked to send.
class _RecordingBridge extends ExternalSignerBridge {
  _RecordingBridge(this.account);

  /// The address the "wallet app" approved on the other side.
  final String account;

  final List<Map<String, Object?>> sent = [];

  @override
  String get label => 'WalletConnect';

  @override
  Future<List<String>> accounts() async => [account];

  @override
  Future<String> sendTransaction({
    required int chainId,
    required Map<String, Object?> transaction,
  }) async {
    sent.add({'chainId': chainId, ...transaction});
    return _broadcastHash;
  }

  @override
  Future<void> disconnect() async {}
}

Erc20Service _serviceFor(String url) => Erc20Service(
  rpcUrls: {'eth': url},
  rpcLists: {
    'eth': [url],
  },
);

void main() {
  test(
    'a watch-only account refuses to transfer without touching the node',
    () async {
      final node = await _FakeNode.start();
      final service = _serviceFor(node.url);

      await expectLater(
        service.transferWithSigner(
          signer: WatchOnlyEvmSigner(_watchAddress),
          chainKey: 'eth',
          tokenAddress: _tokenAddress,
          toAddress: _recipient,
          amountBaseUnits: BigInt.from(1000),
        ),
        throwsA(
          isA<EvmSignerException>().having(
            (e) => e.message,
            'message',
            contains('watch-only'),
          ),
        ),
      );

      // The refusal is decided locally: no eth_call, no estimate, no broadcast.
      expect(node.requests, 0);
      service.dispose();
      await node.close();
    },
  );

  test('an external account sends the eth_sendTransaction shape and keeps its '
      'hash', () async {
    final node = await _FakeNode.start();
    final service = _serviceFor(node.url);
    final bridge = _RecordingBridge(_watchAddress);

    final hash = await service.transferWithSigner(
      signer: ExternalEvmSigner(bridge: bridge, address: _watchAddress),
      chainKey: 'eth',
      tokenAddress: _tokenAddress,
      toAddress: _recipient,
      amountBaseUnits: BigInt.from(1000),
    );

    expect(hash, _broadcastHash);
    expect(bridge.sent, hasLength(1));
    final sent = bridge.sent.single;
    expect(sent['chainId'], 1);
    expect(sent['to'], _tokenAddress);
    expect(sent['from'], _watchAddress);
    // transfer(address,uint256) selector plus the 32-byte arguments.
    final data = sent['data'] as String;
    expect(data.startsWith('0xa9059cbb'), isTrue);
    expect(data.length, 2 + 8 + 64 + 64);
    expect(data.contains('3333333333333333333333333333333333333333'), isTrue);
    // No request went to this app's RPC: the bridge owns the broadcast.
    expect(node.requests, 0);

    service.dispose();
    await node.close();
  });

  test('revoke clears the allowance with approve(spender, 0) and logs a '
      'revoke', () async {
    final directory = await Directory.systemTemp.createTemp('evm_revoke_test');
    final previousJournal = EvmTxJournal.instance;
    EvmTxJournal.instance = EvmTxJournal(
      directory: () async => directory,
      clock: () => 7,
    );
    final node = await _FakeNode.start();
    final service = _serviceFor(node.url);
    final bridge = _RecordingBridge(_watchAddress);
    addTearDown(() async {
      EvmTxJournal.instance = previousJournal;
      service.dispose();
      await node.close();
      await directory.delete(recursive: true);
    });

    final hash = await service.revokeApprovalWithSigner(
      signer: ExternalEvmSigner(bridge: bridge, address: _watchAddress),
      chainKey: 'eth',
      tokenAddress: _tokenAddress,
      spender: _recipient,
    );

    expect(hash, _broadcastHash);
    // approve(address,uint256) with a zero amount is the ERC20 revoke.
    final data = bridge.sent.single['data'] as String;
    expect(data.startsWith('0x095ea7b3'), isTrue);
    expect(data.length, 2 + 8 + 64 + 64);
    expect(data.substring(10, 74), contains(_recipient.substring(2)));
    expect(data.substring(74), '0' * 64);

    final entry = EvmTxJournal.instance.records.single;
    expect(entry.kind, EvmTxKind.revoke);
    expect(entry.hash, _broadcastHash);
    expect(entry.chainKey, 'eth');
    expect(entry.tokenAddress, _tokenAddress);
    expect(entry.to, _recipient);
    expect(entry.amountBaseUnits, '0');
    expect(entry.explorerUrl, isNotNull);
  });

  test(
    'a broadcast transfer is logged with its amount in base units',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'evm_send_log_test',
      );
      final previousJournal = EvmTxJournal.instance;
      EvmTxJournal.instance = EvmTxJournal(
        directory: () async => directory,
        clock: () => 9,
      );
      final node = await _FakeNode.start();
      final service = _serviceFor(node.url);
      final bridge = _RecordingBridge(_watchAddress);
      addTearDown(() async {
        EvmTxJournal.instance = previousJournal;
        service.dispose();
        await node.close();
        await directory.delete(recursive: true);
      });

      await service.transferWithSigner(
        signer: ExternalEvmSigner(bridge: bridge, address: _watchAddress),
        chainKey: 'eth',
        tokenAddress: _tokenAddress,
        toAddress: _recipient,
        amountBaseUnits: BigInt.from(12345),
      );

      final entry = EvmTxJournal.instance.records.single;
      expect(entry.kind, EvmTxKind.tokenSend);
      expect(entry.from, _watchAddress);
      expect(entry.to, _recipient);
      expect(entry.tokenAddress, _tokenAddress);
      expect(entry.amountBaseUnits, '12345');
      expect(entry.status, EvmTxStatus.broadcast);
    },
  );

  test(
    'a local account fills the transaction and broadcasts through the pool',
    () async {
      final node = await _FakeNode.start();
      final service = _serviceFor(node.url);
      final signer = LocalEvmSigner(_localKey);

      final hash = await service.transferWithSigner(
        signer: signer,
        chainKey: 'eth',
        tokenAddress: _tokenAddress,
        toAddress: _recipient,
        amountBaseUnits: BigInt.from(1000),
      );

      expect(hash, _broadcastHash);
      expect(node.rawTransactions, hasLength(1));
      // A signed EIP-1559 payload starts with its type byte, a legacy one with
      // 0xf8/0xf9; either way the node received a raw signed transaction.
      expect(node.rawTransactions.single.startsWith('0x'), isTrue);
      expect(node.methods, contains('eth_sendRawTransaction'));
      // The nonce and gas were resolved here rather than left to the node's
      // eth_sendTransaction, which would have required the key on the server.
      expect(node.methods, contains('eth_getTransactionCount'));
      expect(node.methods, isNot(contains('eth_sendTransaction')));

      service.dispose();
      await node.close();
    },
  );
}
