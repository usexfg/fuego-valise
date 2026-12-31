import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/network_config.dart';
import 'daemon_manager.dart';
import 'fuego_rpc_service.dart';

/// How the wallet reaches the Fuego chain.
enum ConnectionMode {
  /// Embedded/local fuegod via fuego_walletd --local (desktop default).
  local,

  /// Local fuego_walletd proxy talking to a remote seed node (mobile default).
  remote,
}

enum NodeChoiceKind { ownNode, automatic, named }

/// Which node the user wants.
class NodeChoice {
  final NodeChoiceKind kind;

  /// Set for [NodeChoiceKind.named] only.
  final String? host;
  final int? port;

  const NodeChoice.ownNode()
    : kind = NodeChoiceKind.ownNode,
      host = null,
      port = null;
  const NodeChoice.automatic()
    : kind = NodeChoiceKind.automatic,
      host = null,
      port = null;
  const NodeChoice.named(String this.host, int this.port)
    : kind = NodeChoiceKind.named;

  @override
  bool operator ==(Object other) =>
      other is NodeChoice &&
      other.kind == kind &&
      other.host == host &&
      other.port == port;

  @override
  int get hashCode => Object.hash(kind, host, port);

  @override
  String toString() => kind == NodeChoiceKind.named
      ? 'NodeChoice.named($host:$port)'
      : 'NodeChoice.${kind.name}';
}

/// A known node as last probed.
class NodeCandidate {
  final String host;
  final int port;
  final bool reachable;
  final int height;

  /// `mainnet` or `testnet` as the node reports it; null when it does not.
  final String? network;
  final Duration responseTime;

  const NodeCandidate({
    required this.host,
    required this.port,
    this.reachable = false,
    this.height = 0,
    this.network,
    this.responseTime = Duration.zero,
  });
}

typedef NodeProbe = Future<NodeCandidate> Function(String host, int port);

/// Resolved endpoints after connection setup.
class ConnectionEndpoints {
  final ConnectionMode mode;
  final String walletHost;
  final int walletPort;
  final String chainHost;
  final int chainPort;
  final bool proxyRunning;
  final String? error;

  /// The local node failed and this session uses a remote one; [mode] is
  /// still the user's choice.
  final bool fallbackActive;

  /// Too few nodes answered to check the chosen node's height against others.
  final bool nodeUnconfirmed;

  /// The named node stopped answering. Offer automatic selection.
  final bool namedNodeDown;

  /// This walletd replaced an earlier one, so it holds no wallet yet.
  final bool walletdReplaced;

  const ConnectionEndpoints({
    required this.mode,
    required this.walletHost,
    required this.walletPort,
    required this.chainHost,
    required this.chainPort,
    required this.proxyRunning,
    this.error,
    this.fallbackActive = false,
    this.walletdReplaced = false,
    this.namedNodeDown = false,
    this.nodeUnconfirmed = false,
  });

  /// Base URL for all wallet JSON-RPC (always the proxy when it is up).
  String get walletBaseUrl => 'http://$walletHost:$walletPort';

  /// Chain (fuegod) endpoint — local loopback in local mode, seed node in remote.
  String get chainBaseUrl => 'http://$chainHost:$chainPort';

  bool get ok => error == null && proxyRunning;
}

/// Single source of truth for local vs remote daemon connection.
///
/// Desktop defaults to its own node, phones to automatic remote selection.
/// Phones never run a node.
///
/// Overrides (priority high → low):
/// 1. `FUEGO_USE_LOCAL_NODE` env (`1`/`true` or `0`/`false`), desktop only
/// 2. User preference in SharedPreferences
/// 3. Platform default
class NodeConnection {
  static const _prefsModeKey = 'node_connection_mode';
  static const _prefsHostKey = 'node_remote_host';
  static const _prefsPortKey = 'node_remote_port';
  static const prefsNetworkKey = 'node_network';
  static const _prefsChoiceKey = 'node_remote_choice';
  static const _prefsAskedKey = 'node_question_answered';
  static const int _maxBlocksFromMedian = 5;
  static const int _answersForMajority = 3;
  static const int _missedProbesBeforeDown = 3;

  final DaemonManager daemonManager;
  final FuegoRPCService rpcService;
  NetworkConfig _networkConfig;

  final bool isPhone;
  final NodeProbe _probe;
  final Duration nodeCheckInterval;

  ConnectionMode _mode;
  NodeChoiceKind _remoteKind;
  bool _needsNodeQuestion = false;
  Timer? _nodeWatch;
  int _missedProbes = 0;
  bool _namedNodeDown = false;
  bool _nodeUnconfirmed = false;
  String _remoteHost;
  int _remotePort;
  ConnectionEndpoints? _last;
  final List<void Function(ConnectionEndpoints)> _listeners = [];

  bool _fallbackActive = false;
  bool _useTestnet = false;
  int _connectSeq = 0;
  int _connecting = 0;
  bool _hadProxy = false;
  Future<ConnectionEndpoints>? _latestConnect;
  String _activeHost = '127.0.0.1';
  int _activePort = 0;

  NodeConnection({
    required this.daemonManager,
    required this.rpcService,
    required NetworkConfig networkConfig,
    ConnectionMode? mode,
    String? remoteHost,
    int? remotePort,
    bool? isPhone,
    NodeProbe? probe,
    this.nodeCheckInterval = const Duration(seconds: 15),
  }) : _networkConfig = networkConfig,
       isPhone = isPhone ?? daemonManager.isPhone,
       _probe = probe ?? probeNode,
       _mode = mode ?? platformDefaultMode(),
       _remoteKind = remoteHost == null
           ? NodeChoiceKind.automatic
           : NodeChoiceKind.named,
       _remoteHost = remoteHost ?? _defaultRemoteHost(networkConfig),
       _remotePort = remotePort ?? networkConfig.daemonRpcPort {
    if (this.isPhone) _mode = ConnectionMode.remote;
    daemonManager
      ..onDaemonsChanged = _onDaemonsChanged
      ..onLocalNodeFailed = _fallBackToRemote;
  }

  NetworkConfig get networkConfig => _networkConfig;
  ConnectionMode get mode => _mode;
  String get remoteHost => _remoteHost;
  int get remotePort => _remotePort;
  ConnectionEndpoints? get lastEndpoints => _last;
  bool get useLocalNode => _mode == ConnectionMode.local;
  bool get fallbackActive => _fallbackActive;

  NodeChoice get choice => _mode == ConnectionMode.local
      ? const NodeChoice.ownNode()
      : _remoteKind == NodeChoiceKind.named
      ? NodeChoice.named(_remoteHost, _remotePort)
      : const NodeChoice.automatic();

  /// Whether to put the node question to the user: once for a desktop user
  /// whose saved mode is remote, once on a phone's first run.
  bool get needsNodeQuestion => _needsNodeQuestion;

  Future<void> markNodeQuestionAnswered() async {
    _needsNodeQuestion = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsAskedKey, true);
  }

  static bool get isDesktop =>
      !kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);

  static bool get isMobile => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// Desktop → local, mobile/web → remote.
  static ConnectionMode platformDefaultMode() {
    final env = Platform.environment['FUEGO_USE_LOCAL_NODE'];
    if (env != null) {
      final v = env.toLowerCase();
      if (v == '1' || v == 'true') return ConnectionMode.local;
      if (v == '0' || v == 'false') return ConnectionMode.remote;
    }
    return isDesktop ? ConnectionMode.local : ConnectionMode.remote;
  }

  static String _defaultRemoteHost(NetworkConfig config) {
    final env = Platform.environment['FUEGO_DAEMON_HOST'];
    if (env != null && env.isNotEmpty) return env;
    final seed = config.defaultSeedNode;
    if (seed.contains(':')) return seed.split(':').first;
    return seed.isNotEmpty ? seed : '207.244.247.64';
  }

  static int _defaultRemotePort(NetworkConfig config) {
    final env = Platform.environment['FUEGO_DAEMON_PORT'];
    if (env != null) {
      final p = int.tryParse(env);
      if (p != null) return p;
    }
    final seed = config.defaultSeedNode;
    if (seed.contains(':')) {
      final p = int.tryParse(seed.split(':').last);
      if (p != null) return p;
    }
    return config.daemonRpcPort;
  }

  void addListener(void Function(ConnectionEndpoints) cb) => _listeners.add(cb);
  void removeListener(void Function(ConnectionEndpoints) cb) =>
      _listeners.remove(cb);

  void _notify(ConnectionEndpoints ep) {
    _last = ep;
    for (final cb in List.of(_listeners)) {
      try {
        cb(ep);
      } catch (e) {
        debugPrint('[node] listener error: $e');
      }
    }
  }

  /// Load user preference (if any). Env still wins over prefs for mode.
  Future<void> loadPreferences() async {
    final env = Platform.environment['FUEGO_USE_LOCAL_NODE'];
    final prefs = await SharedPreferences.getInstance();

    if (env == null) {
      final stored = prefs.getString(_prefsModeKey);
      if (stored == 'local') {
        _mode = ConnectionMode.local;
      } else if (stored == 'remote') {
        _mode = ConnectionMode.remote;
      } else {
        _mode = platformDefaultMode();
      }
    } else {
      _mode = platformDefaultMode();
    }
    if (isPhone) _mode = ConnectionMode.remote;

    final host = prefs.getString(_prefsHostKey);
    if (host != null && host.isNotEmpty) {
      _remoteHost = host;
    } else {
      _remoteHost = _defaultRemoteHost(networkConfig);
    }

    final port = prefs.getInt(_prefsPortKey);
    if (port != null && port > 0) {
      _remotePort = port;
    } else {
      _remotePort = _defaultRemotePort(networkConfig);
    }

    final savedKind = prefs.getString(_prefsChoiceKey);
    final envHost = Platform.environment['FUEGO_DAEMON_HOST'] ?? '';
    if (envHost.isNotEmpty || savedKind == 'named') {
      _remoteKind = NodeChoiceKind.named;
    } else if (savedKind == 'auto') {
      _remoteKind = NodeChoiceKind.automatic;
    } else {
      // Saved before choices existed: only a host that is not a seed was
      // certainly typed by the user.
      final isSeed = _seedCandidates(
        includeSaved: false,
      ).any((c) => c.host == _remoteHost && c.port == _remotePort);
      _remoteKind = isSeed
          ? NodeChoiceKind.automatic
          : NodeChoiceKind.named;
    }

    _needsNodeQuestion =
        !(prefs.getBool(_prefsAskedKey) ?? false) &&
        (isPhone || prefs.getString(_prefsModeKey) == 'remote');

    debugPrint(
      '[node] prefs loaded mode=$_mode host=$_remoteHost:$_remotePort '
      '(platformDefault=${platformDefaultMode()})',
    );
  }

  Future<void> _savePreferences() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsModeKey,
      _mode == ConnectionMode.local ? 'local' : 'remote',
    );
    await prefs.setString(_prefsHostKey, _remoteHost);
    await prefs.setInt(_prefsPortKey, _remotePort);
    await prefs.setString(
      _prefsChoiceKey,
      _remoteKind == NodeChoiceKind.named ? 'named' : 'auto',
    );
  }

  /// Saved node first, then the network's seeds.
  List<({String host, int port})> _seedCandidates({bool includeSaved = true}) {
    final seen = <String>{};
    final out = <({String host, int port})>[];

    void add(String host, int port) {
      final key = '$host:$port';
      if (host.isEmpty || seen.contains(key)) return;
      seen.add(key);
      out.add((host: host, port: port));
    }

    if (includeSaved) add(_remoteHost, _remotePort);
    for (final seed in networkConfig.seedNodes) {
      if (seed.contains(':')) {
        final parts = seed.split(':');
        final p = int.tryParse(parts.last) ?? networkConfig.daemonRpcPort;
        add(parts.first, p);
      } else {
        add(seed, networkConfig.daemonRpcPort);
      }
    }
    return out;
  }

  /// Asks a node for `getinfo` (3s timeout).
  static Future<NodeCandidate> probeNode(String host, int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    final watch = Stopwatch()..start();
    try {
      final req = await client.getUrl(Uri.parse('http://$host:$port/getinfo'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200 || body.length > 65536) {
        return NodeCandidate(host: host, port: port);
      }
      final data = jsonDecode(body);
      if (data is! Map || data['height'] is! int) {
        return NodeCandidate(host: host, port: port);
      }
      final network = data['network'];
      return NodeCandidate(
        host: host,
        port: port,
        reachable: true,
        height: data['height'] as int,
        network: network is String ? network : null,
        responseTime: watch.elapsed,
      );
    } catch (_) {
      return NodeCandidate(host: host, port: port);
    } finally {
      client.close(force: true);
    }
  }

  /// Each known node with its reachability, height and response time.
  Future<List<NodeCandidate>> candidates() => Future.wait(
    _seedCandidates().map((c) => _probe(c.host, c.port)),
  );

  /// The fastest node on [network] whose height is within 5 blocks of the
  /// median answer, so one false height cannot exclude the honest nodes. With
  /// fewer than three answers there is no majority: all are accepted and the
  /// choice is not [confirmed].
  static ({NodeCandidate node, bool confirmed})? pickAutomatic(
    List<NodeCandidate> nodes, {
    required String network,
  }) {
    final usable = nodes
        .where(
          (n) => n.reachable && (n.network == null || n.network == network),
        )
        .toList();
    if (usable.isEmpty) return null;
    final confirmed = usable.length >= _answersForMajority;
    if (confirmed) {
      final heights = usable.map((n) => n.height).toList()..sort();
      // The lower median is always one of the answers, so a node survives.
      final median = heights[(heights.length - 1) ~/ 2];
      usable.removeWhere(
        (n) => (n.height - median).abs() > _maxBlocksFromMedian,
      );
    }
    usable.sort((a, b) => a.responseTime.compareTo(b.responseTime));
    return (node: usable.first, confirmed: confirmed);
  }

  String get _network => networkConfig.isTestnet ? 'testnet' : 'mainnet';

  Future<({String host, int port})> _resolveRemote() async {
    _nodeUnconfirmed = false;
    if (!_fallbackActive && _remoteKind == NodeChoiceKind.named) {
      return (host: _remoteHost, port: _remotePort);
    }
    final best = pickAutomatic(await candidates(), network: _network);
    _nodeUnconfirmed = !(best?.confirmed ?? false);
    if (best != null) return (host: best.node.host, port: best.node.port);
    // Still start the wallet; the node watch moves on when one answers.
    return _seedCandidates(includeSaved: false).firstOrNull ??
        (host: _remoteHost, port: _remotePort);
  }

  void _watchNode() {
    _nodeWatch?.cancel();
    _missedProbes = 0;
    var probing = false;
    final seq = _connectSeq;
    _nodeWatch = Timer.periodic(nodeCheckInterval, (_) async {
      if (probing) return;
      probing = true;
      final node = await _probe(_activeHost, _activePort);
      probing = false;
      if (seq != _connectSeq) return;
      _onNodeProbed(node.reachable);
    });
  }

  void _onNodeProbed(bool reachable) {
    final named = !_fallbackActive && _remoteKind == NodeChoiceKind.named;
    if (reachable) {
      _missedProbes = 0;
      if (_namedNodeDown) {
        _namedNodeDown = false;
        _publish(replaced: false);
      }
      return;
    }
    if (++_missedProbes < _missedProbesBeforeDown) return;
    _missedProbes = 0;
    if (named) {
      if (!_namedNodeDown) {
        _namedNodeDown = true;
        _publish(replaced: false);
      }
    } else {
      unawaited(_moveToAnotherNode());
    }
  }

  Future<void> _moveToAnotherNode() async {
    final seq = _connectSeq;
    final best = pickAutomatic(
      await candidates(),
      network: _network,
    )?.node;
    if (seq != _connectSeq || best == null) return;
    if (best.host == _activeHost && best.port == _activePort) return;
    await connect(useTestnet: _useTestnet);
  }

  /// Start daemons for the current mode and point [rpcService] at the wallet proxy.
  ///
  /// Always prefers a local `fuego_walletd` HTTP proxy on 127.0.0.1. Local mode
  /// adds `--local` (walletd owns fuegod). Remote mode, or a session fallback,
  /// points the proxy at a reachable seed from [NetworkConfig.seedNodes].
  ///
  /// A call made while another is running replaces it, and both return the
  /// result of the newest.
  Future<ConnectionEndpoints> connect({bool useTestnet = false}) {
    final seq = ++_connectSeq;
    final result = _connect(seq, useTestnet).then<ConnectionEndpoints>((ep) {
      if (seq == _connectSeq) return ep;
      return _latestConnect!;
    });
    return _latestConnect = result;
  }

  Future<ConnectionEndpoints> _connect(int seq, bool useTestnet) async {
    debugPrint('[node] === connect mode=$_mode testnet=$useTestnet ===');
    _useTestnet = useTestnet;
    _nodeWatch?.cancel();
    _namedNodeDown = false;
    _connecting++;
    try {
      await daemonManager.stopAll();
      if (seq != _connectSeq) return _stopped();

      final local = _mode == ConnectionMode.local && !_fallbackActive;
      var host = '127.0.0.1';
      var port = networkConfig.daemonRpcPort;
      if (!local) {
        final seed = await _resolveRemote();
        if (seq != _connectSeq) return _stopped();
        host = seed.host;
        port = seed.port;
      }

      final startErr = await daemonManager.startAll(
        useLocalNode: local,
        useTestnet: useTestnet,
        daemonHost: host,
        daemonPort: port,
        startSwapd: true,
      );
      if (seq != _connectSeq) return _stopped();
      _activeHost = host;
      _activePort = port;
      if (!local) _watchNode();
      return _publish(replaced: _hadProxy, startError: startErr);
    } finally {
      _connecting--;
    }
  }

  ConnectionEndpoints _publish({required bool replaced, String? startError}) {
    final local = _mode == ConnectionMode.local && !_fallbackActive;
    final walletPort = daemonManager.walletdPort;
    final up = daemonManager.walletdRunning;
    // Wallet JSON-RPC always hits the local proxy.
    rpcService.updateNode('127.0.0.1', port: walletPort);
    String? error;
    if (!up) {
      error =
          startError ??
          daemonManager.daemonErrors['walletd'] ??
          'Wallet service is restarting';
    } else if (_fallbackActive) {
      error =
          'Local node failed; using remote $_activeHost:$_activePort '
          'for this session';
    } else if (_namedNodeDown) {
      error = 'Your node $_activeHost:$_activePort is not answering';
    }
    final ep = ConnectionEndpoints(
      mode: _mode,
      walletHost: '127.0.0.1',
      walletPort: walletPort,
      chainHost: _activeHost,
      chainPort: local ? daemonManager.chainPort : _activePort,
      proxyRunning: up,
      error: error,
      fallbackActive: _fallbackActive,
      namedNodeDown: _namedNodeDown,
      nodeUnconfirmed: !local && _nodeUnconfirmed,
      walletdReplaced: up && replaced,
    );
    if (up) _hadProxy = true;
    debugPrint(
      '[node] proxy ${up ? "up" : "down"} ${ep.walletBaseUrl} '
      '(chain ${ep.chainBaseUrl})',
    );
    _notify(ep);
    return ep;
  }

  ConnectionEndpoints _stopped() => ConnectionEndpoints(
    mode: _mode,
    walletHost: '127.0.0.1',
    walletPort: daemonManager.walletdPort,
    chainHost: _activeHost,
    chainPort: _activePort,
    proxyRunning: false,
    error: 'Connection stopped',
  );

  void _onDaemonsChanged({required bool replaced}) {
    if (_connecting > 0 || _last == null) return;
    _publish(replaced: replaced);
  }

  void _fallBackToRemote() {
    if (_mode != ConnectionMode.local || _fallbackActive) return;
    _fallbackActive = true;
    unawaited(connect(useTestnet: _useTestnet));
  }

  /// Saves [choice] and connects with it.
  Future<ConnectionEndpoints> setNodeChoice(
    NodeChoice choice, {
    bool useTestnet = false,
  }) async {
    if (choice.kind == NodeChoiceKind.named) {
      return switchToRemote(
        host: choice.host!,
        port: choice.port,
        useTestnet: useTestnet,
      );
    }
    final own = choice.kind == NodeChoiceKind.ownNode;
    if (own && isPhone) return _rejected('Phones use a remote node');
    _mode = own ? ConnectionMode.local : ConnectionMode.remote;
    if (!own) _remoteKind = NodeChoiceKind.automatic;
    _fallbackActive = false;
    await markNodeQuestionAnswered();
    await _savePreferences();
    return connect(useTestnet: useTestnet);
  }

  ConnectionEndpoints _rejected(String error) => ConnectionEndpoints(
    mode: ConnectionMode.remote,
    walletHost: '127.0.0.1',
    walletPort: daemonManager.walletdPort,
    chainHost: _remoteHost,
    chainPort: _remotePort,
    proxyRunning: false,
    error: error,
  );

  /// The node a typed `host` or `host:port` names, or null when the address is
  /// malformed or blocked (SSRF guard, ADV-01).
  static NodeChoice? parseNodeAddress(String input, {required int port}) {
    var host = input.trim();
    var number = port;
    if (host.contains(':') && !host.startsWith('[')) {
      final parts = host.split(':');
      if (parts.length != 2) return null;
      host = parts.first.trim();
      number = int.tryParse(parts.last.trim()) ?? 0;
    }
    if (number < 1 || number > 65535 || !_isValidRemoteHost(host)) return null;
    return NodeChoice.named(host, number);
  }

  /// User switches to built-in local node.
  Future<ConnectionEndpoints> switchToLocal({bool useTestnet = false}) =>
      setNodeChoice(const NodeChoice.ownNode(), useTestnet: useTestnet);

  /// User names a remote node (still through the wallet service).
  Future<ConnectionEndpoints> switchToRemote({
    required String host,
    int? port,
    bool useTestnet = false,
  }) async {
    final node = parseNodeAddress(host, port: port ?? _remotePort);
    if (node == null) return _rejected('Invalid or blocked node address');
    _remoteHost = node.host!;
    _remotePort = node.port!;
    _remoteKind = NodeChoiceKind.named;
    _mode = ConnectionMode.remote;
    _fallbackActive = false;
    await markNodeQuestionAnswered();
    await _savePreferences();
    return connect(useTestnet: useTestnet);
  }

  /// Switches mainnet/testnet at runtime: retargets ports and seeds, persists
  /// the choice for the next launch, then reconnects.
  Future<ConnectionEndpoints> switchNetwork(NetworkConfig config) async {
    _networkConfig = config;
    _fallbackActive = false;
    rpcService.updateNetworkConfig(config);
    // A named node belongs to the network it was named on.
    _remoteKind = NodeChoiceKind.automatic;
    _remoteHost = _defaultRemoteHost(config);
    _remotePort = _defaultRemotePort(config);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefsNetworkKey,
      config.isTestnet ? 'testnet' : 'mainnet',
    );
    await _savePreferences();
    daemonManager.useNetwork(config);
    return connect(useTestnet: config.isTestnet);
  }

  /// SSRF guard: allow DNS names + IPv4/IPv6, block link-local/metadata and obvious bad patterns.
  static bool _isValidRemoteHost(String host) {
    final h = host.trim();
    if (h.isEmpty || h.length > 253) return false;
    if (h.contains(' ') ||
        h.contains('\t') ||
        h.contains('\n') ||
        h.contains('/'))
      return false;
    // Block link-local/cloud metadata and loopback tricks
    if (h.startsWith('169.254.') || h == '0.0.0.0' || h == '::' || h == '::1')
      return false;
    if (h.startsWith('169.254.') || h.contains('metadata.google.internal'))
      return false;
    // IPv4
    if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(h)) {
      final parts = h.split('.').map(int.tryParse).toList();
      if (parts.any((p) => p == null || p < 0 || p > 255)) return false;
      // Already blocked 0.0.0.0 and 169.254 above; allow private for testnet
      return true;
    }
    // DNS name
    if (!RegExp(r'^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,61}[a-zA-Z0-9])?$').hasMatch(h))
      return false;
    if (h.contains('..') || h.startsWith('-') || h.startsWith('.'))
      return false;
    return true;
  }

  /// Rebinds the wallet service after the app was suspended.
  Future<void> resume() => daemonManager.resume();

  Future<void> disconnect({bool appExiting = false}) async {
    _connectSeq++;
    _nodeWatch?.cancel();
    _latestConnect = Future.value(_stopped());
    _last = null;
    await daemonManager.stopAll(appExiting: appExiting);
  }
}
