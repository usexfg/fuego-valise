import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/chain_info.dart';
import '../models/swap_models.dart';
import 'swap_config_service.dart';
import 'walletd_auth.dart';
import 'walletd_health.dart';

/// Watches walletd (and through it the node) and xfg-swapd, and tells the
/// screens what it finds.
class DaemonEventBus {
  DaemonEventBus({
    this.swapTokenProvider = SwapConfigService.readControlToken,
    this.interval = const Duration(seconds: 5),
  });

  static const String eventSpv = 'spv_status';
  static const _answerWait = Duration(seconds: 4);

  final Future<String> Function() swapTokenProvider;
  final Duration interval;

  final StreamController<DaemonEvent> _controller =
      StreamController<DaemonEvent>.broadcast();
  Stream<DaemonEvent> get stream => _controller.stream;

  final ValueNotifier<DaemonHealthSnapshot> health = ValueNotifier(
    const DaemonHealthSnapshot(),
  );

  /// host:port of the node while it can serve the wallet, else null. Screens
  /// load again when it changes.
  final ValueNotifier<String?> usableNode = ValueNotifier(null);
  final ValueNotifier<bool> swapdReady = ValueNotifier(false);

  Timer? _timer;
  bool _polling = false;
  int walletdPort = 18189;
  int swapdPort = 18902;

  /// Why walletd is not running, when its process ended.
  String? Function() walletdFailure = () => null;

  /// Why xfg-swapd is not running; [swapdWanted] is false when it is not set up.
  String? Function() swapdFailure = () => null;
  bool Function() swapdWanted = () => false;

  void start({required int walletdPort, required int swapdPort}) {
    stop();
    this.walletdPort = walletdPort;
    this.swapdPort = swapdPort;
    unawaited(poll());
    _timer = Timer.periodic(interval, (_) => unawaited(poll()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void dispose() {
    stop();
    _controller.close();
    health.dispose();
    usableNode.dispose();
    swapdReady.dispose();
  }

  Future<void> poll() async {
    if (_polling) return;
    _polling = true;
    try {
      final (walletd, walletdError) = await _askWalletd();
      final wanted = swapdWanted();
      final swapdRunning = wanted && await _swapdAnswers();
      if (_controller.isClosed) return;
      health.value = DaemonHealthSnapshot(
        isKnown: true,
        walletd: walletd,
        walletdError: walletdError,
        swapdWanted: wanted,
        swapdRunning: swapdRunning,
        swapdError: wanted && !swapdRunning
            ? swapdFailure() ?? 'starting'
            : null,
      );
      final node = walletd?.node;
      usableNode.value = node != null && node.isReady ? node.address : null;
      swapdReady.value = swapdRunning;
      if (swapdRunning) await _pollAndEmitSpv();
    } catch (error) {
      debugPrint('[EventBus] $error');
    } finally {
      _polling = false;
    }
  }

  Future<(WalletdHealth?, String?)> _askWalletd() async {
    // Whatever answers on the port now is not ours and must not get the token.
    if (walletdFailure() case final reason?) return (null, reason);
    try {
      final reply = await _request(
        'GET',
        walletdPort,
        '/health',
        token: WalletdAuth.token,
      );
      return (WalletdHealth.fromJson(reply), null);
    } on FormatException {
      return (null, 'port $walletdPort answers, but not as walletd');
    } catch (_) {
      return (null, 'starting');
    }
  }

  Future<bool> _swapdAnswers() async {
    try {
      await _request('GET', swapdPort, '/health');
      return true;
    } catch (_) {
      return false;
    }
  }

  /// [token] must be the one of the daemon that owns [port].
  Future<Map<String, dynamic>> _request(
    String method,
    int port,
    String path, {
    String? token,
    Object? body,
  }) async {
    final client = HttpClient()..connectionTimeout = _answerWait;
    try {
      return await () async {
        final request = await client.openUrl(
          method,
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        if (token != null && token.isNotEmpty) {
          request.headers.set('Authorization', 'Bearer $token');
        }
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.add(utf8.encode(jsonEncode(body)));
        }
        final response = await request.close();
        final text = await response.transform(utf8.decoder).join();
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode}');
        }
        return jsonDecode(text) as Map<String, dynamic>;
      }().timeout(_answerWait);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _pollAndEmitSpv() async {
    final List<Map<String, dynamic>> swaps = await _fetchSpvSwaps();
    if (swaps.isEmpty) {
      return;
    }
    final List<Map<String, dynamic>> filtered = <Map<String, dynamic>>[];
    for (final Map<String, dynamic> raw in swaps) {
      final String state = _extractState(raw);
      if (_isTerminalState(state)) {
        continue;
      }
      final String? txid = _extractCtrLockTxId(raw);
      if (txid == null || txid.isEmpty) {
        continue;
      }
      final int confirmations =
          _extractInt(raw, [
            'confirmations',
            'confirmations',
            'confirmations',
          ]) ??
          0;
      final int requiredConfirmations =
          _extractInt(raw, [
            'requiredConfirmations',
            'required_confirmations',
          ]) ??
          6;
      final int blockHeight =
          _extractInt(raw, ['blockHeight', 'block_height']) ?? 0;
      final bool spvVerified =
          _extractBool(raw, ['spvVerified', 'spv_verified']) ?? false;
      final String explorerUrl = _explorerUrlFor(raw, txid);
      final Map<String, dynamic> entry = <String, dynamic>{
        'swapId': _extractString(raw, ['swapId', 'swap_id']) ?? '',
        'confirmations': confirmations,
        'requiredConfirmations': requiredConfirmations,
        'spvVerified': spvVerified,
        'blockHeight': blockHeight,
        'explorerUrl': explorerUrl,
      };
      filtered.add(entry);
    }
    if (filtered.isEmpty) {
      return;
    }
    // Ensure controller still open for eventSpv.
    if (_controller.isClosed) {
      return;
    }
    final Map<String, dynamic> payload = <String, dynamic>{
      'swaps': filtered,
      'count': filtered.length,
      'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    };
    _emit(eventSpv, payload);
    debugPrint('[EventBus] emitted $eventSpv with ${filtered.length} swap(s)');
  }

  Future<List<Map<String, dynamic>>> _fetchSpvSwaps() async {
    final reply = await _request(
      'POST',
      swapdPort,
      '/',
      token: await swapTokenProvider(),
      body: {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'list_swaps',
        'params': <String, dynamic>{},
      },
    );
    final result = reply['result'];
    final swaps = result is Map<String, dynamic> ? result['swaps'] : null;
    return swaps is List
        ? swaps.whereType<Map<String, dynamic>>().toList()
        : const [];
  }

  String _extractState(Map<String, dynamic> raw) {
    final dynamic params = raw['params'];
    if (params is Map) {
      final dynamic s = params['state'] ?? params['stateName'];
      if (s is String && s.isNotEmpty) {
        return s;
      }
    }
    final dynamic direct = raw['state'] ?? raw['stateName'];
    if (direct is String && direct.isNotEmpty) {
      return direct;
    }
    if (direct is num) {
      return direct.toString();
    }
    return '';
  }

  String? _extractCtrLockTxId(Map<String, dynamic> raw) {
    final List<String> keys = <String>[
      'ctrLockTxId',
      'ctr_lock_txid',
      'ctrLockTxid',
      'ctrLockTxId',
    ];
    final dynamic params = raw['params'];
    if (params is Map) {
      for (final String k in keys) {
        final dynamic v = params[k];
        if (v is String && v.isNotEmpty) {
          return v;
        }
      }
    }
    for (final String k in keys) {
      final dynamic v = raw[k];
      if (v is String && v.isNotEmpty) {
        return v;
      }
    }
    return null;
  }

  int? _extractInt(Map<String, dynamic> raw, List<String> keys) {
    final dynamic params = raw['params'];
    if (params is Map) {
      for (final String k in keys) {
        final dynamic v = params[k];
        if (v is num) {
          return v.toInt();
        }
      }
    }
    for (final String k in keys) {
      final dynamic v = raw[k];
      if (v is num) {
        return v.toInt();
      }
    }
    return null;
  }

  bool? _extractBool(Map<String, dynamic> raw, List<String> keys) {
    final dynamic params = raw['params'];
    if (params is Map) {
      for (final String k in keys) {
        final dynamic v = params[k];
        if (v is bool) {
          return v;
        }
      }
    }
    for (final String k in keys) {
      final dynamic v = raw[k];
      if (v is bool) {
        return v;
      }
    }
    return null;
  }

  String? _extractString(Map<String, dynamic> raw, List<String> keys) {
    final dynamic params = raw['params'];
    if (params is Map) {
      for (final String k in keys) {
        final dynamic v = params[k];
        if (v is String && v.isNotEmpty) {
          return v;
        }
      }
    }
    for (final String k in keys) {
      final dynamic v = raw[k];
      if (v is String && v.isNotEmpty) {
        return v;
      }
    }
    return null;
  }

  String _explorerUrlFor(Map<String, dynamic> raw, String txid) {
    final String? pairName = _extractPairName(raw);
    if (pairName == null || pairName.isEmpty) {
      return '';
    }
    // Delegates to ChainInfo so there is one explorer map, not two.
    return ChainInfo.explorerTxUrl(pairName, txid);
  }

  String? _extractPairName(Map<String, dynamic> raw) {
    final dynamic params = raw['params'];
    int? pairId;
    if (params is Map) {
      final dynamic v = params['pair'];
      if (v is num) {
        pairId = v.toInt();
      }
    }
    if (pairId == null) {
      final dynamic v = raw['pair'];
      if (v is num) {
        pairId = v.toInt();
      }
    }
    if (pairId == null) {
      return null;
    }
    // Derived from SwapPairSdk rather than a local id table: a hardcoded
    // 0-11 map silently dropped ten wired pairs (GLEEC, RHC, AVAX, CRO, BOB,
    // UNI, XPL, PLS, MON, OP) and emitted `POLYGON` for id 11, which no
    // ChainInfo map is keyed by — so those rows lost their explorer link.
    return SwapPairSdk.tryFromId(pairId)?.ticker;
  }

  bool _isTerminalState(String state) {
    const Set<String> terminal = <String>{
      'ADAPTOR_XFG_SPENT',
      'ADAPTOR_REFUNDED',
      'AFK_CLAIMED',
      'AFK_REFUNDED',
      'FAILED',
      'XFG_REFUNDED',
      'XFG_CLAIMED',
      'CTR_CLAIMED',
      'CTR_REFUNDED',
    };
    if (terminal.contains(state)) {
      return true;
    }
    return false;
  }

  void _emit(String type, Map<String, dynamic> payload) {
    if (_controller.isClosed) return;
    _controller.add(
      DaemonEvent(type: type, payload: payload, time: DateTime.now()),
    );
  }
}

/// Typed event from the daemon event bus.
class DaemonEvent {
  final String type;
  final Map<String, dynamic> payload;
  final DateTime time;

  const DaemonEvent({
    required this.type,
    required this.payload,
    required this.time,
  });
}

class DaemonHealthSnapshot {
  const DaemonHealthSnapshot({
    this.isKnown = false,
    this.walletd,
    this.walletdError,
    this.swapdWanted = false,
    this.swapdRunning = false,
    this.swapdError,
  });

  /// False until the first look.
  final bool isKnown;
  final WalletdHealth? walletd;
  final String? walletdError;

  /// xfg-swapd runs only once cross-chain swaps are set up.
  final bool swapdWanted;
  final bool swapdRunning;
  final String? swapdError;

  bool get walletdRunning => walletd != null;
  NodeHealth? get node => walletd?.node;
  bool get swapdHealthy => !swapdWanted || swapdRunning;

  bool get allHealthy =>
      (node?.isReady ?? false) && !node!.isFallback && swapdHealthy;

  /// Nothing is broken: a daemon is still starting or the node is syncing.
  bool get isOnlyWaiting =>
      swapdHealthy &&
      switch (node?.state) {
        null => walletdError == 'starting',
        NodeState.starting || NodeState.syncing || NodeState.ready => true,
        NodeState.unreachable || NodeState.wrongNetwork => false,
      };

  String get displayText => [
    if (node == null)
      'Wallet service: ${walletdError ?? 'starting'}'
    else if (!node!.isReady || node!.isFallback || swapdHealthy)
      node!.summary,
    if (!swapdHealthy) 'Swap service: $swapdError',
  ].join(' \u2022 ');
}
