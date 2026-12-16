import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web3dart/json_rpc.dart';
import 'package:web3dart/web3dart.dart';

/// The chain could not be read: every endpoint failed.
class EvmRpcUnavailable implements Exception {
  const EvmRpcUnavailable(this.chain, this.cause);

  final String chain;
  final Object? cause;

  @override
  String toString() =>
      'no public RPC answered $chain${cause == null ? '' : ': $cause'}';
}

/// An endpoint answered, and the answer was an error: a revert, bad params, a
/// rejected transaction.
///
/// Failover stops here on purpose. Every endpoint follows the same chain, so
/// asking the next one repeats the question, and a revert has to reach the
/// caller unchanged or the UI cannot tell "this call is invalid" from "this
/// provider is down".
class EvmRpcRejected implements Exception {
  const EvmRpcRejected(this.chain, this.endpoint, this.detail);

  final String chain;
  final String endpoint;
  final String detail;

  @override
  String toString() => '$chain rejected the call at $endpoint: $detail';
}

/// An endpoint answered with a non-2xx HTTP status. That is transport trouble,
/// not a verdict on the call, so the next endpoint is tried.
class EvmEndpointHttpFailure implements Exception {
  const EvmEndpointHttpFailure(this.statusCode);

  final int statusCode;

  @override
  String toString() => 'HTTP $statusCode';
}

class _WrongChain implements Exception {
  const _WrongChain(this.message);
  final String message;

  @override
  String toString() => message;
}

/// The public JSON-RPC endpoints of one EVM chain, tried in order.
///
/// A user does not need to run a node: the lists ship in `chains.yaml`
/// (`rpcs`) and are generated into `kChainRpcLists`. What makes that safe is
/// what this class refuses to do.
///
/// - An endpoint that answers a different chain id is dropped for the session
///   before any data is trusted, so a swapped or mistyped endpoint cannot make
///   the wallet read another chain's balances or HTLC state.
/// - Plain `http` is accepted only for loopback, where "public" does not
///   apply. Everything else is `https`.
/// - Only failures outside the call move on: a dead socket, a timeout, a
///   non-2xx status, a body that is not JSON-RPC. A revert or any other
///   JSON-RPC error is the chain's answer and is thrown, never retried
///   elsewhere ([EvmRpcRejected]).
/// - A failing endpoint is skipped for [cooldown] instead of costing a timeout
///   on every later call.
/// - Retries only ever cover work whose repeat cannot change the outcome: a
///   read, or the broadcast of already-signed bytes (same nonce, same hash).
///   Signing is never repeated, so a second transaction cannot appear.
///
/// A single provider is still a trust assumption. Reads that decide whether a
/// swap may proceed (lock state, confirmations) belong on two independent
/// endpoints with agreement, not one [read] result.
class EvmRpcPool {
  EvmRpcPool(
    this.chain,
    Iterable<String> urls, {
    this.chainId,
    this.cooldown = const Duration(seconds: 60),
    DateTime Function()? clock,
  }) : urls = _usable(urls),
       clock = clock ?? DateTime.now;

  final String chain;

  /// Endpoints in preference order. The first is the primary.
  final List<String> urls;

  /// Expected chain id; every endpoint must answer it before it is used.
  final int? chainId;

  /// How long an endpoint that failed is skipped.
  final Duration cooldown;

  /// Injected in tests so cooldown expiry can be checked without waiting.
  final DateTime Function() clock;

  final Map<String, Web3Client> _clients = {};
  final Map<String, _EndpointRpc> _rpcs = {};
  final Map<String, http.Client> _transports = {};
  final Map<String, DateTime> _downUntil = {};
  final Set<String> _rejected = {};
  final Set<String> _verified = {};

  bool get isEmpty => urls.isEmpty;

  /// Endpoints not proven to serve another chain.
  List<String> get live =>
      urls.where((url) => !_rejected.contains(url)).toList(growable: false);

  List<String> get _ordered {
    bool down(String url) => _downUntil[url]?.isAfter(clock()) ?? false;
    final ready = live.where((url) => !down(url));
    final cooling = live.where(down);
    return [...ready, ...cooling];
  }

  Web3Client _clientFor(String url) =>
      _clients.putIfAbsent(url, () => Web3Client.custom(_rpcFor(url)));

  _EndpointRpc _rpcFor(String url) => _rpcs.putIfAbsent(
    url,
    () => _EndpointRpc(url, _transports.putIfAbsent(url, () => http.Client())),
  );

  /// Run a read against the first endpoint that answers, verifying its chain
  /// id once per session. Throws [EvmRpcUnavailable] when none answers and
  /// [EvmRpcRejected] the moment one answers with an error.
  Future<T> read<T>(Future<T> Function(Web3Client client) call) async {
    Object? last;
    for (final url in _ordered) {
      final client = _clientFor(url);
      try {
        await _acceptChainId(url, client);
        final value = await call(client);
        _downUntil.remove(url);
        return value;
      } on _WrongChain catch (error) {
        // Never ask this endpoint again in this session.
        _rejected.add(url);
        last = error;
      } on RPCError catch (error) {
        throw EvmRpcRejected(chain, url, error.toString());
      } on EvmEndpointHttpFailure catch (error) {
        last = error;
        _cool(url);
      } on FormatException catch (error) {
        // Not JSON-RPC: a block page or a proxy error. Broken endpoint.
        last = error;
        _cool(url);
      } on Object catch (error) {
        if (!_isTransportFailure(error)) rethrow;
        last = error;
        _cool(url);
      }
    }
    throw EvmRpcUnavailable(chain, last);
  }

  /// A raw JSON-RPC call with the same failover and error rules as [read].
  ///
  /// Fee suggestions are not wrapped by web3dart, and hard-coding them would
  /// mean quoting a price no endpoint agreed to.
  Future<Object?> rpc(String method, [List<Object?> params = const []]) async {
    Object? last;
    for (final url in _ordered) {
      final endpoint = _rpcFor(url);
      try {
        await _acceptChainIdRaw(url, endpoint);
        final response = await endpoint.call(
          method,
          List<Object?>.from(params),
        );
        _downUntil.remove(url);
        return response.result;
      } on _WrongChain catch (error) {
        _rejected.add(url);
        last = error;
      } on RPCError catch (error) {
        throw EvmRpcRejected(chain, url, error.toString());
      } on EvmEndpointHttpFailure catch (error) {
        last = error;
        _cool(url);
      } on FormatException catch (error) {
        last = error;
        _cool(url);
      } on Object catch (error) {
        if (!_isTransportFailure(error)) rethrow;
        last = error;
        _cool(url);
      }
    }
    throw EvmRpcUnavailable(chain, last);
  }

  /// Send already-signed bytes to the first endpoint that accepts them.
  ///
  /// Unlike signing, this is safe to move on from: the bytes carry a fixed
  /// nonce and signature, so every endpoint that accepts them produces the
  /// same transaction hash. A JSON-RPC error (nonce too low, already known,
  /// insufficient funds) is the chain's verdict and is thrown unchanged as
  /// [EvmRpcRejected], because asking a second provider would only repeat it.
  Future<String> broadcast(Uint8List signedTransaction) =>
      read((client) => client.sendRawTransaction(signedTransaction));

  Future<void> _acceptChainId(String url, Web3Client client) async {
    final expected = chainId;
    if (expected == null || _verified.contains(url)) return;
    final answered = (await client.getChainId()).toInt();
    if (answered != expected) {
      throw _WrongChain('$url answers chain id $answered, expected $expected');
    }
    _verified.add(url);
  }

  Future<void> _acceptChainIdRaw(String url, _EndpointRpc endpoint) async {
    final expected = chainId;
    if (expected == null || _verified.contains(url)) return;
    final response = await endpoint.call('eth_chainId');
    final raw = response.result;
    final answered = raw is String ? _hexToInt(raw).toInt() : -1;
    if (answered != expected) {
      throw _WrongChain('$url answers chain id $answered, expected $expected');
    }
    _verified.add(url);
  }

  static BigInt _hexToInt(String hex) {
    final clean = hex.startsWith('0x') ? hex.substring(2) : hex;
    return clean.isEmpty ? BigInt.zero : BigInt.parse(clean, radix: 16);
  }

  void _cool(String url) => _downUntil[url] = clock().add(cooldown);

  void dispose() {
    for (final client in _clients.values) {
      client.dispose();
    }
    _clients.clear();
    _rpcs.clear();
    for (final transport in _transports.values) {
      transport.close();
    }
    _transports.clear();
  }

  /// A dead socket, a timeout, or an HTTP-level failure: the call never
  /// reached the chain, so another endpoint can be asked.
  ///
  /// Types are matched by name for the socket family so this file stays free of
  /// `dart:io` and keeps building for web.
  static bool _isTransportFailure(Object error) {
    if (error is http.ClientException || error is TimeoutException) return true;
    final name = error.runtimeType.toString();
    return name == 'SocketException' ||
        name == 'HandshakeException' ||
        name == 'HttpException' ||
        name == 'TlsException' ||
        name == 'ClientException';
  }

  static List<String> _usable(Iterable<String> urls) {
    final out = <String>[];
    for (final raw in urls) {
      final url = raw.trim();
      final uri = Uri.tryParse(url);
      if (uri == null || uri.host.isEmpty) continue;
      final loopback =
          uri.host == '127.0.0.1' ||
          uri.host == 'localhost' ||
          uri.host == '::1';
      final allowed =
          uri.scheme == 'https' || (uri.scheme == 'http' && loopback);
      if (allowed && !out.contains(url)) out.add(url);
    }
    return out;
  }
}

/// JSON-RPC for one endpoint, keeping the HTTP status visible.
///
/// web3dart's `JsonRPC` throws the same `RPCError` for a revert and for a 503
/// that carries a JSON error body, and drops the status either way. Failover
/// has to tell those apart, so the pool speaks the wire format itself.
class _EndpointRpc extends RpcService {
  _EndpointRpc(super.url, this._http);

  final http.Client _http;
  int _id = 1;

  @override
  Future<RPCResponse> call(String function, [List<dynamic>? params]) async {
    final response = await _http.post(
      Uri.parse(url),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({
        'jsonrpc': '2.0',
        'method': function,
        'params': params ?? const [],
        'id': _id++,
      }),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw EvmEndpointHttpFailure(response.statusCode);
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('JSON-RPC response is not an object');
    }
    final error = decoded['error'];
    if (error is Map) {
      throw RPCError(
        (error['code'] as num?)?.toInt() ?? -1,
        error['message'] as String? ?? 'JSON-RPC error',
        error['data'],
      );
    }
    return RPCResponse(
      (decoded['id'] as num?)?.toInt() ?? 0,
      decoded['result'],
    );
  }
}
