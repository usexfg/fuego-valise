import 'package:web3dart/web3dart.dart';

import 'evm_rpc_pool.dart';

/// How an account authorises a transaction.
enum EvmSignerKind {
  /// Key material in this app's secure storage.
  local,

  /// Address only: visible and readable, never able to sign.
  watchOnly,

  /// Signing happens outside this process: a WalletConnect session or a
  /// hardware bridge. No key material ever reaches the app.
  external,
}

/// A signer could not authorise the transaction.
class EvmSignerException implements Exception {
  const EvmSignerException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One account's ability to authorise a transaction.
///
/// Local, watch-only and external accounts share this interface so the send
/// path never branches on where the key lives. [send] resolves to a
/// transaction hash in every case: a local signer signs here and broadcasts, an
/// external signer asks its bridge to submit the same transaction.
abstract class EvmSigner {
  EvmSignerKind get kind;

  /// EIP-55 checksummed address.
  String get address;

  bool get canSign => kind != EvmSignerKind.watchOnly;

  Future<String> send({
    required EvmRpcPool pool,
    required int chainId,
    required Transaction transaction,
  });
}

/// A key held in platform secure storage.
class LocalEvmSigner extends EvmSigner {
  LocalEvmSigner(String privateKeyHex) : _credentials = _parse(privateKeyHex);

  final EthPrivateKey _credentials;

  @override
  EvmSignerKind get kind => EvmSignerKind.local;

  @override
  String get address => _credentials.address.hexEip55;

  @override
  Future<String> send({
    required EvmRpcPool pool,
    required int chainId,
    required Transaction transaction,
  }) async {
    final client = pool.primaryClient;
    if (client == null) {
      throw EvmRpcUnavailable(pool.chain, 'no endpoint configured');
    }
    var signed = await client.signTransaction(
      _credentials,
      transaction,
      chainId: chainId,
    );
    // web3dart returns the EIP-1559 payload without its transaction-type byte;
    // broadcasting that is rejected as a malformed legacy transaction. Its own
    // sendTransaction() prepends 0x02 for the same reason.
    if (transaction.isEIP1559) {
      signed = prependTransactionType(0x02, signed);
    }
    // Rebroadcasting the same signed bytes is idempotent (same hash, same
    // nonce), so failover here cannot produce a second transaction.
    return pool.read((candidate) => candidate.sendRawTransaction(signed));
  }

  static EthPrivateKey _parse(String privateKeyHex) {
    final clean = privateKeyHex.trim().replaceFirst(RegExp('^0[xX]'), '');
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(clean)) {
      throw const EvmSignerException(
        'EVM private key must be 64 hexadecimal characters',
      );
    }
    return EthPrivateKey.fromHex(clean);
  }
}

/// An address the app can watch but cannot spend from.
class WatchOnlyEvmSigner extends EvmSigner {
  WatchOnlyEvmSigner(this.address);

  @override
  final String address;

  @override
  EvmSignerKind get kind => EvmSignerKind.watchOnly;

  @override
  bool get canSign => false;

  @override
  Future<String> send({
    required EvmRpcPool pool,
    required int chainId,
    required Transaction transaction,
  }) async {
    throw EvmSignerException(
      '$address is watch-only: connect a signer to send',
    );
  }
}

/// What a WalletConnect session or a hardware bridge implements.
///
/// The bridge owns the connection and the approval UI on the other side. It
/// returns only a transaction hash, so a hosted relay or a USB device never
/// sees anything but the transaction the user already confirmed here.
abstract class ExternalSignerBridge {
  /// Label the UI shows, e.g. "WalletConnect" or "Ledger".
  String get label;

  /// Accounts the user approved on the other side, EIP-55 where possible.
  Future<List<String>> accounts();

  /// Submit [transaction] on [chainId]; resolves to the transaction hash.
  Future<String> sendTransaction({
    required int chainId,
    required Map<String, Object?> transaction,
  });

  Future<void> disconnect();
}

class ExternalEvmSigner extends EvmSigner {
  ExternalEvmSigner({required this.bridge, required this.address});

  final ExternalSignerBridge bridge;

  @override
  final String address;

  @override
  EvmSignerKind get kind => EvmSignerKind.external;

  @override
  Future<String> send({
    required EvmRpcPool pool,
    required int chainId,
    required Transaction transaction,
  }) => bridge.sendTransaction(
    chainId: chainId,
    transaction: describeTransaction(transaction),
  );
}

String _hexData(List<int> bytes) =>
    '0x${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';

/// The JSON-RPC `eth_sendTransaction` shape a remote signer expects.
///
/// Amounts are hex wei and data is 0x-prefixed hex, because that is what every
/// WalletConnect wallet and hardware bridge reads; passing Dart ints or raw
/// bytes is the usual reason a pairing "connects but cannot sign".
Map<String, Object?> describeTransaction(Transaction transaction) {
  final data = transaction.data;
  final from = transaction.from;
  return {
    if (transaction.to != null) 'to': transaction.to!.hex,
    if (from != null) 'from': from.hex,
    if (transaction.value != null)
      'value': '0x${transaction.value!.getInWei.toRadixString(16)}',
    if (data != null && data.isNotEmpty) 'data': _hexData(data),
    if (transaction.nonce != null)
      'nonce': '0x${transaction.nonce!.toRadixString(16)}',
    if (transaction.maxGas != null)
      'gas': '0x${transaction.maxGas!.toRadixString(16)}',
    if (transaction.maxFeePerGas != null)
      'maxFeePerGas':
          '0x${transaction.maxFeePerGas!.getInWei.toRadixString(16)}',
    if (transaction.maxPriorityFeePerGas != null)
      'maxPriorityFeePerGas':
          '0x${transaction.maxPriorityFeePerGas!.getInWei.toRadixString(16)}',
    if (transaction.gasPrice != null)
      'gasPrice': '0x${transaction.gasPrice!.getInWei.toRadixString(16)}',
  };
}
