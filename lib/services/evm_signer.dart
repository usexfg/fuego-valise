import 'dart:typed_data';

import 'package:web3dart/web3dart.dart';

import 'evm_fee_presets.dart';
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

  /// Tip used when no endpoint suggests one: 1 gwei, low enough to be
  /// accepted on every chain this app supports and high enough to be mined.
  static final BigInt defaultPriorityFeeWei = BigInt.from(1000000000);

  @override
  Future<String> send({
    required EvmRpcPool pool,
    required int chainId,
    required Transaction transaction,
  }) async {
    final prepared = await fillTransactionDefaults(
      pool: pool,
      transaction: transaction,
      from: transaction.from ?? _credentials.address,
    );
    var signed = signTransactionRaw(prepared, _credentials, chainId: chainId);
    // web3dart returns the EIP-1559 payload without its transaction-type byte;
    // broadcasting that is rejected as a malformed legacy transaction. Its own
    // sendTransaction() prepends 0x02 for the same reason.
    if (prepared.isEIP1559) {
      signed = prependTransactionType(0x02, signed);
    }
    // Broadcasting already-signed bytes is idempotent (same hash, same nonce),
    // so moving to the next endpoint cannot produce a second transaction.
    return pool.broadcast(signed);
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

/// Fill the fields a transaction cannot be signed without.
///
/// A caller that hands over [Transaction] with only `to`/`value`/`data` is the
/// normal case in this app, and signing that unchanged produces a transaction
/// with nonce 0 that every node rejects (or worse, replays an old slot). So:
///
/// - nonce comes from `eth_getTransactionCount` at `pending`, not `latest`, or
///   two sends in a row reuse the same nonce;
/// - gas units come from `eth_estimateGas` against the same endpoint set, so a
///   call that would revert fails here, before any gas is spent;
/// - fees follow the chain: an EIP-1559 block gets `maxFeePerGas =
///   2 × baseFee + tip` (a fee that survives six blocks of base-fee growth),
///   a pre-1559 block gets `eth_gasPrice`. A caller who sets any fee field is
///   left alone, and `gasPrice` means a legacy transaction on purpose.
///
/// Every one of these goes through [EvmRpcPool], so each read fails over
/// instead of depending on the first endpoint being up.
Future<Transaction> fillTransactionDefaults({
  required EvmRpcPool pool,
  required Transaction transaction,
  required EthereumAddress from,
}) async {
  // RLP cannot encode an absent value or data field, so they are defaulted
  // before anything else; a native transfer simply carries no data.
  var prepared = transaction.copyWith(
    value: transaction.value ?? EtherAmount.zero(),
    data: transaction.data ?? Uint8List(0),
  );
  if (prepared.nonce == null) {
    final nonce = await pool.read(
      (client) =>
          client.getTransactionCount(from, atBlock: const BlockNum.pending()),
    );
    prepared = prepared.copyWith(nonce: nonce);
  }
  // Fees before gas: some nodes refuse to estimate without a price, so the
  // estimate has to carry whatever the fee step decided.
  if (prepared.gasPrice == null) {
    final baseFee = await pool
        .read((client) => client.getBlockInformation())
        .then((block) => block.baseFeePerGas?.getInWei);
    if (baseFee == null) {
      // Pre-1559 chain: a max fee would be ignored at best, rejected at worst.
      final gasPrice = await pool.read((client) => client.getGasPrice());
      // The normal tier pays the quote as-is, which is what this path always
      // did; going through the calculator keeps the UI's three tiers and this
      // fill from drifting apart.
      prepared = prepared.copyWith(
        gasPrice: EtherAmount.inWei(
          EvmFeePresets.legacy(
            gasPrice: gasPrice.getInWei,
          ).normal.effectiveGasPrice,
        ),
      );
    } else {
      final tip =
          prepared.maxPriorityFeePerGas?.getInWei ??
          await _suggestPriorityFee(pool);
      final maxFee =
          prepared.maxFeePerGas?.getInWei ??
          EvmFeePresets.eip1559(
            baseFee: baseFee,
            priorityFee: tip,
          ).normal.maxFeePerGas;
      prepared = prepared.copyWith(
        maxPriorityFeePerGas: EtherAmount.inWei(tip),
        maxFeePerGas: EtherAmount.inWei(maxFee),
      );
    }
  }

  if (prepared.maxGas == null) {
    final gas = await pool.read(
      (client) => client.estimateGas(
        sender: from,
        to: prepared.to,
        value: prepared.value,
        data: prepared.data,
        gasPrice: prepared.gasPrice,
      ),
    );
    prepared = prepared.copyWith(maxGas: gas.toInt());
  }
  return prepared;
}

/// `eth_maxPriorityFeePerGas` when the endpoint offers it, else the default.
///
/// Endpoints that do not implement the method answer with a JSON-RPC error, so
/// this never marks the endpoint down and never blocks a send.
Future<BigInt> _suggestPriorityFee(EvmRpcPool pool) async {
  try {
    final raw = await pool.rpc('eth_maxPriorityFeePerGas');
    if (raw is String && raw.startsWith('0x')) {
      final clean = raw.substring(2);
      if (clean.isNotEmpty) return BigInt.parse(clean, radix: 16);
    }
  } on Object {
    // Not every chain implements the method; the default is the fallback.
  }
  return LocalEvmSigner.defaultPriorityFeeWei;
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
