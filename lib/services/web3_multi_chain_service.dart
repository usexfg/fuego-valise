import 'dart:developer' as dev;
import 'dart:typed_data';
import 'package:web3dart/web3dart.dart';
import 'package:solana/solana.dart' as solana;
import 'package:solana/base58.dart';
import 'package:solana/encoder.dart' as solana_encoder;
import '../models/chain_registry.g.dart';
import '../models/erc20_token.dart';
import 'erc20_service.dart';
import 'evm_endpoint_overrides.dart';
import 'evm_rpc_pool.dart';
import 'evm_signer.dart';
import 'evm_tx_journal.dart';

/// Result of one native-balance probe.
///
/// `ok: false` means the chain could not be read at all — [amount] is then
/// meaningless and must be rendered as unknown, never as zero.
class ChainBalanceProbe {
  const ChainBalanceProbe({required this.amount, required this.ok, this.note});

  final double amount;
  final bool ok;
  final String? note;
}

class Web3MultiChainService {
  solana.RpcClient? _solRpcClient;
  String _ethRpcUrl;
  String _solRpcUrl;

  /// Public primary endpoint per chain, for display (keys: eth/arb/base/…).
  final Map<String, String> _evmRpcUrls = {};

  /// Every chain's endpoints, with failover and chain-id checks. Reads and
  /// writes both go through here: a broadcast of already-signed bytes is
  /// idempotent, so a fallback endpoint can carry it when the primary is down.
  final Map<String, EvmRpcPool> _evmPools = {};
  Erc20Service? _erc20;
  Erc20Service get erc20 {
    _erc20 ??= Erc20Service(
      rpcUrls: Map<String, String>.from(_evmRpcUrls),
      rpcLists: {for (final e in _evmPools.entries) e.key: e.value.urls},
    );
    return _erc20!;
  }

  // Canonical defaults — generated from chains.yaml via tool/gen_chains.dart.
  // Getters (not consts): Dart can't const-index into a map literal.
  // defaultSolRpc stays hand-written: Solana is outside the EvmChainKey set.
  static String get defaultEthRpc => kChainRpcs['eth']!;
  static String get defaultArbRpc => kChainRpcs['arb']!;
  static String get defaultBaseRpc => kChainRpcs['base']!;
  static String get defaultBscRpc => kChainRpcs['bsc']!;
  static String get defaultPolyRpc => kChainRpcs['poly']!;
  static const defaultSolRpc = 'https://api.mainnet-beta.solana.com';

  /// Canonical EVM chain ids for all 33 supported chains (generated).
  static Map<String, int> get chainIds => kChainIds;

  /// Default per-chain RPC endpoints (generated from chains.yaml).
  static const Map<String, String> _defaultEvmRpcs = kChainRpcs;

  Web3MultiChainService({String ethRpcUrl = '', String solRpcUrl = ''})
    : _ethRpcUrl = ethRpcUrl.isEmpty ? defaultEthRpc : ethRpcUrl,
      _solRpcUrl = solRpcUrl.isEmpty ? defaultSolRpc : solRpcUrl {
    _solRpcClient = solana.RpcClient(_solRpcUrl);
    for (final e in _defaultEvmRpcs.entries) {
      final override = e.key == 'eth' ? ethRpcUrl.trim() : '';
      // Empty means "whatever this chain is configured for", which is the user's
      // saved pair when there is one and the shipped endpoints otherwise.
      _configureChain(e.key, override.isEmpty ? const [] : [override]);
    }
    _erc20 = Erc20Service(
      rpcUrls: Map<String, String>.from(_evmRpcUrls),
      rpcLists: {for (final e in _evmPools.entries) e.key: e.value.urls},
    );
  }

  /// The public endpoints shipped for a chain (chains.yaml `rpcs`).
  static List<String> _shippedEndpoints(String chain) =>
      kChainRpcLists[chain] ??
      [if (kChainRpcs[chain] != null) kChainRpcs[chain]!];

  /// Point one chain at the given endpoints, in preference order — a node of
  /// the user's own, a primary plus a fallback, or (empty) the shipped ones.
  /// No EVM chain needs a node of its own to be readable.
  void _configureChain(String chain, List<String> endpoints) {
    final typed = endpoints
        .map((url) => url.trim())
        .where((url) => url.isNotEmpty)
        .toList(growable: false);
    // A chain the user pointed somewhere in swap settings keeps that
    // destination for every service built in this session, not just the one
    // that happened to receive the call.
    final configured = typed.isEmpty
        ? EvmEndpointOverrides.forChain(chain)
        : null;
    final list =
        configured ?? (typed.isEmpty ? _shippedEndpoints(chain) : typed);
    if (list.isEmpty) return;
    final pool = EvmRpcPool(chain, list, chainId: chainIds[chain]);
    if (pool.isEmpty) {
      // The pool keeps only https endpoints (http on loopback). Saying so here
      // beats saving a setting that can never be contacted.
      throw ArgumentError(
        '$chain endpoints must be https, or http on this machine: $list',
      );
    }
    _evmPools[chain]?.dispose();
    _evmPools[chain] = pool;
    _evmRpcUrls[chain] = list.first;
    if (chain == 'eth') _ethRpcUrl = list.first;
    _erc20?.setRpcUrls(chain, list);
  }

  void setEthRpc(String rpcUrl) => setEvmRpc('eth', rpcUrl);

  /// Set RPC for a specific EVM chain. An empty URL restores the shipped
  /// public endpoints.
  void setEvmRpc(String chain, String rpcUrl) =>
      setEvmEndpoints(chain, rpcUrl.trim().isEmpty ? const [] : [rpcUrl]);

  /// Set the primary endpoint and its fallbacks for one chain.
  ///
  /// Both the wallet's reads and its broadcasts walk this list, so a dead
  /// primary does not stop a swap from being sent. An empty list restores the
  /// shipped public endpoints.
  void setEvmEndpoints(String chain, List<String> urls) =>
      _configureChain(chain.toLowerCase(), urls);

  /// The endpoint pool of one chain, for a signer that needs to send.
  EvmRpcPool? poolFor(String chain) => _evmPools[chain.toLowerCase()];

  EvmRpcPool _requirePool(String chain) =>
      poolFor(chain) ??
      (throw EvmRpcUnavailable(chain, 'no endpoint configured'));

  void setSolRpc(String rpcUrl) {
    _solRpcUrl = rpcUrl.isEmpty ? defaultSolRpc : rpcUrl;
    _solRpcClient = solana.RpcClient(_solRpcUrl);
  }

  int getChainId(String chain) => chainIds[chain.toLowerCase()] ?? 1;

  /// Read a native balance through the chain's endpoint pool.
  Future<double> _nativeBalance(String chain, String address) {
    final pool = _evmPools[chain];
    if (pool == null) {
      throw EvmRpcUnavailable(chain, 'no endpoint configured');
    }
    return pool
        .read((client) => client.getBalance(EthereumAddress.fromHex(address)))
        .then((balance) => balance.getValueInUnit(EtherUnit.ether));
  }

  Future<double> getEthBalance(String address) async {
    try {
      return await _nativeBalance('eth', address);
    } catch (e) {
      dev.log('Error fetching ETH balance: $e');
      return 0.0;
    }
  }

  Future<double> getEvmBalance(String address, {String chain = 'eth'}) async {
    // Tempo has no native gas token — eth_getBalance returns a constant fake
    // (0x9612...26c9). Report 0 and use TIP-20 balances via Erc20Service instead.
    if (chain.toLowerCase() == 'tempo') {
      dev.log('Tempo has no native balance — use TIP-20 token balances');
      return 0.0;
    }
    try {
      return await _nativeBalance(chain.toLowerCase(), address);
    } catch (e) {
      dev.log('Error fetching $chain balance: $e');
      return 0.0;
    }
  }

  // ── ERC20 delegation (USDT/USDC via Erc20Service) ──────────────────

  Future<BigInt> getErc20Balance({
    required String holderAddress,
    required String tokenAddress,
    String chain = 'eth',
  }) => erc20.balanceOf(
    chainKey: chain,
    tokenAddress: tokenAddress,
    holderAddress: holderAddress,
  );

  Future<double> getErc20BalanceAsDouble({
    required String holderAddress,
    required Erc20Token token,
  }) => erc20.balanceAsDouble(token: token, holderAddress: holderAddress);

  Future<int> getErc20Decimals({
    required String tokenAddress,
    String chain = 'eth',
  }) => erc20.decimals(chainKey: chain, tokenAddress: tokenAddress);

  Future<BigInt> getErc20Allowance({
    required String owner,
    required String spender,
    required String tokenAddress,
    String chain = 'eth',
  }) => erc20.allowance(
    chainKey: chain,
    tokenAddress: tokenAddress,
    owner: owner,
    spender: spender,
  );

  Future<String> sendErc20({
    required String privateKey,
    required String tokenAddress,
    required String toAddress,
    required BigInt amountBaseUnits,
    String chain = 'eth',
  }) => erc20.transfer(
    chainKey: chain,
    privateKey: privateKey,
    tokenAddress: tokenAddress,
    toAddress: toAddress,
    amountBaseUnits: amountBaseUnits,
  );

  Future<String> sendErc20Token({
    required String privateKey,
    required Erc20Token token,
    required String toAddress,
    required String amountDisplay,
  }) => erc20.transferToken(
    token: token,
    privateKey: privateKey,
    toAddress: toAddress,
    amountDisplay: amountDisplay,
  );

  Future<String> approveErc20({
    required String privateKey,
    required String tokenAddress,
    required String spender,
    required BigInt amountBaseUnits,
    String chain = 'eth',
  }) => erc20.approve(
    chainKey: chain,
    privateKey: privateKey,
    tokenAddress: tokenAddress,
    spender: spender,
    amountBaseUnits: amountBaseUnits,
  );

  /// Approve from any signer: a local key, or an external/watched account that
  /// only produces a hash.
  Future<String> approveErc20WithSigner({
    required EvmSigner signer,
    required String tokenAddress,
    required String spender,
    required BigInt amountBaseUnits,
    String chain = 'eth',
  }) => erc20.approveWithSigner(
    signer: signer,
    chainKey: chain,
    tokenAddress: tokenAddress,
    spender: spender,
    amountBaseUnits: amountBaseUnits,
  );

  Future<double> getSolBalance(String address) async {
    try {
      final balance = await _solRpcClient!.getBalance(address);
      return balance.value / 1000000000.0;
    } catch (e) {
      dev.log('Error fetching SOL balance: $e');
      return 0.0;
    }
  }

  /// Probe one chain's native gas-token balance without collapsing failures
  /// into `0.0`.
  ///
  /// [getEvmBalance] deliberately swallows RPC errors so the swap UI keeps
  /// working, which is fine there and wrong here: a portfolio must be able to
  /// say "unknown" for an unreachable chain instead of reporting an empty
  /// wallet. Callers get [ChainBalanceProbe.ok] plus a short [ChainBalanceProbe.note].
  Future<ChainBalanceProbe> probeNativeBalance(
    String address,
    String chainKey, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final k = chainKey.toLowerCase();
    // Tempo has no native gas token — eth_getBalance returns a constant fake
    // (0x9612…26c9). Report zero and point at TIP-20 balances instead.
    if (k == 'tempo') {
      return const ChainBalanceProbe(
        amount: 0,
        ok: true,
        note: 'No native gas token — TIP-20 only',
      );
    }
    if (!EvmChainKey.values.any((e) => e.key == k)) {
      return ChainBalanceProbe(amount: 0, ok: false, note: 'No $k adapter');
    }
    final endpoints = _evmPools[k]?.live.length ?? 0;
    try {
      final amount = await _nativeBalance(k, address).timeout(timeout);
      return ChainBalanceProbe(amount: amount, ok: true);
    } on Object {
      return ChainBalanceProbe(
        amount: 0,
        ok: false,
        note: 'No RPC answered ($endpoints endpoint(s) tried)',
      );
    }
  }

  Future<double> getBalance(String address, String chain) async {
    final k = chain.toLowerCase();
    if (k == 'sol') return getSolBalance(address);
    if (EvmChainKey.values.any((e) => e.key == k)) {
      return getEvmBalance(address, chain: k);
    }
    return 0.0;
  }

  /// Send the chain's native token from [signer].
  ///
  /// The signer decides where the key lives: a local key signs here and the
  /// pool broadcasts; a watch-only account refuses; an external signer asks
  /// its bridge. Nonce, gas and fees are filled by the signer, not here.
  Future<String> sendEth(
    EvmSigner signer,
    String toAddress,
    double amount, {
    String chain = 'eth',
  }) async {
    try {
      final receiver = EthereumAddress.fromHex(toAddress);
      final weiAmount = BigInt.from(amount * 1e18);
      final hash = await signer.send(
        pool: _requirePool(chain),
        chainId: getChainId(chain),
        transaction: Transaction(
          to: receiver,
          value: EtherAmount.inWei(weiAmount),
        ),
      );
      _logSend(
        chain: chain,
        hash: hash,
        kind: EvmTxKind.nativeSend,
        from: signer.address,
        to: toAddress,
        amountBaseUnits: weiAmount,
      );
      return hash;
    } catch (e) {
      throw Exception('$chain transfer failed: $e');
    }
  }

  Future<String> lockHtlc({
    required EvmSigner signer,
    required String htlcAddress,
    required String hashlock,
    required int timelock,
    required double amount,
    String chain = 'eth',
  }) async {
    try {
      final receiver = EthereumAddress.fromHex(htlcAddress);
      final weiAmount = BigInt.from(amount * 1e18);
      final hash = await signer.send(
        pool: _requirePool(chain),
        chainId: getChainId(chain),
        transaction: Transaction(
          to: receiver,
          value: EtherAmount.inWei(weiAmount),
          data: Uint8List.fromList(_encodeLockCall(hashlock, timelock)),
        ),
      );
      _logSend(
        chain: chain,
        hash: hash,
        kind: EvmTxKind.htlcLock,
        from: signer.address,
        to: htlcAddress,
        amountBaseUnits: weiAmount,
        note: hashlock,
      );
      return hash;
    } catch (e) {
      throw Exception('$chain HTLC lock failed: $e');
    }
  }

  Future<String> claimHtlc({
    required EvmSigner signer,
    required String htlcAddress,
    required String preimage,
    String chain = 'eth',
  }) async {
    try {
      final hash = await signer.send(
        pool: _requirePool(chain),
        chainId: getChainId(chain),
        transaction: Transaction(
          to: EthereumAddress.fromHex(htlcAddress),
          data: Uint8List.fromList(_encodeClaimCall(preimage)),
        ),
      );
      _logSend(
        chain: chain,
        hash: hash,
        kind: EvmTxKind.htlcClaim,
        from: signer.address,
        to: htlcAddress,
      );
      return hash;
    } catch (e) {
      throw Exception('$chain HTLC claim failed: $e');
    }
  }

  Future<String> refundHtlc({
    required EvmSigner signer,
    required String htlcAddress,
    String chain = 'eth',
  }) async {
    try {
      final hash = await signer.send(
        pool: _requirePool(chain),
        chainId: getChainId(chain),
        transaction: Transaction(
          to: EthereumAddress.fromHex(htlcAddress),
          data: Uint8List.fromList(_encodeRefundCall()),
        ),
      );
      _logSend(
        chain: chain,
        hash: hash,
        kind: EvmTxKind.htlcRefund,
        from: signer.address,
        to: htlcAddress,
      );
      return hash;
    } catch (e) {
      throw Exception('$chain HTLC refund failed: $e');
    }
  }

  /// Record a broadcast hash in the journal.
  ///
  /// Every send path here ends with one of these, so the user can find a
  /// transaction again after the app that sent it is gone. The journal keeps a
  /// hash even when it cannot write its file, and never throws.
  static void _logSend({
    required String chain,
    required String hash,
    required EvmTxKind kind,
    required String from,
    String? to,
    BigInt? amountBaseUnits,
    String? note,
  }) {
    EvmTxJournal.instance.record(
      chainKey: chain.toLowerCase(),
      hash: hash,
      kind: kind,
      from: from,
      to: to,
      amountBaseUnits: amountBaseUnits?.toString(),
      note: note,
    );
  }

  Future<String> sendSol(
    String privateKeyBase58,
    String toAddress,
    double amountSol,
  ) async {
    try {
      final keyBytes = base58decode(privateKeyBase58);
      final sender = await solana.Ed25519HDKeyPair.fromPrivateKeyBytes(
        privateKey: keyBytes.toList(),
      );
      final lamports = (amountSol * 1000000000).toInt();
      final message = solana.Message(
        instructions: [
          solana.SystemInstruction.transfer(
            fundingAccount: sender.publicKey,
            recipientAccount: solana.Ed25519HDPublicKey.fromBase58(toAddress),
            lamports: lamports,
          ),
        ],
      );
      final blockhash = await _solRpcClient!.getLatestBlockhash();
      final compiledMessage = message.compile(
        recentBlockhash: blockhash.value.blockhash,
        feePayer: sender.publicKey,
      );
      final signature = await sender.sign(compiledMessage.toByteArray());
      final tx = solana_encoder.SignedTx(
        signatures: [signature],
        compiledMessage: compiledMessage,
      );
      return await _solRpcClient!.sendTransaction(
        tx.encode(),
        preflightCommitment: solana.Commitment.confirmed,
      );
    } catch (e) {
      throw Exception('SOL transfer failed: $e');
    }
  }

  static List<int> _encodeLockCall(String hashlock, int timelock) {
    final data = <int>[];
    data.addAll([0xb0, 0x6c, 0x95, 0x5c]);
    data.addAll(_pad32Bytes(_hexToBytes(hashlock)));
    data.addAll(_pad32BigInt(BigInt.from(timelock)));
    return data;
  }

  static List<int> _encodeClaimCall(String preimage) {
    final data = <int>[];
    data.addAll([0x43, 0x7e, 0x29, 0x20]);
    data.addAll(_pad32Bytes(_hexToBytes(preimage)));
    return data;
  }

  static List<int> _encodeRefundCall() => [0x2e, 0x1a, 0x4d, 0x40];

  static List<int> _pad32BigInt(BigInt value) =>
      _hexToBytes(value.toRadixString(16).padLeft(64, '0'));
  static List<int> _pad32Bytes(List<int> bytes) => bytes.length >= 32
      ? bytes.sublist(0, 32)
      : List<int>.filled(32 - bytes.length, 0) + bytes;

  static List<int> _hexToBytes(String hex) {
    final clean = hex.startsWith('0x') ? hex.substring(2) : hex;
    final bytes = <int>[];
    for (var i = 0; i < clean.length; i += 2) {
      bytes.add(int.parse(clean.substring(i, i + 2), radix: 16));
    }
    return bytes;
  }

  void dispose() {
    for (final pool in _evmPools.values) {
      pool.dispose();
    }
    _evmPools.clear();
    _erc20?.dispose();
  }

  /// Derive EIP-55 checksummed address from a 64-hex private key. Returns '' on failure.
  static String deriveAddressFromPrivateKey(String privateKey) {
    try {
      final clean = privateKey.startsWith('0x')
          ? privateKey.substring(2)
          : privateKey;
      if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(clean)) return '';
      final creds = EthPrivateKey.fromHex(clean);
      return creds.address.hexEip55;
    } catch (_) {
      return '';
    }
  }
}
