import 'dart:io';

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

/// Where the app sends its calls after connection setup.
class ConnectionEndpoints {
  const ConnectionEndpoints({
    required this.mode,
    required this.walletPort,
    required this.nodeHost,
    required this.nodePort,
    required this.hasWalletd,
    this.error,
  });

  final ConnectionMode mode;
  final int walletPort;

  /// The chosen node. walletd may be using a backup of it.
  final String nodeHost;
  final int nodePort;

  /// False only where walletd is not installed (iOS).
  final bool hasWalletd;

  /// Why walletd did not start. It is still being restarted.
  final String? error;

  String get walletHost => '127.0.0.1';
  String get walletBaseUrl => 'http://$walletHost:$walletPort';

  /// Chain questions go through walletd, which knows which node answers.
  String get chainHost => hasWalletd ? walletHost : nodeHost;
  int get chainPort => hasWalletd ? walletPort : nodePort;

  bool get ok => error == null;
}

/// Single source of truth for local vs remote daemon connection.
///
/// Platform defaults:
/// - Desktop (macOS / Linux / Windows): [ConnectionMode.local]
/// - Mobile (iOS / Android): [ConnectionMode.remote]
///
/// Overrides (priority high → low):
/// 1. `FUEGO_USE_LOCAL_NODE` env (`1`/`true` or `0`/`false`)
/// 2. User preference in SharedPreferences
/// 3. Platform default
class NodeConnection {
  static const _prefsModeKey = 'node_connection_mode';
  static const _prefsHostKey = 'node_remote_host';
  static const _prefsPortKey = 'node_remote_port';
  static const prefsNetworkKey = 'node_network';

  final DaemonManager daemonManager;
  final FuegoRPCService rpcService;
  NetworkConfig _networkConfig;

  ConnectionMode _mode;
  String _remoteHost;
  int _remotePort;
  ConnectionEndpoints? _last;
  final List<void Function(ConnectionEndpoints)> _listeners = [];

  NodeConnection({
    required this.daemonManager,
    required this.rpcService,
    required NetworkConfig networkConfig,
    ConnectionMode? mode,
    String? remoteHost,
    int? remotePort,
  }) : _networkConfig = networkConfig,
       _mode = mode ?? platformDefaultMode(),
       _remoteHost = remoteHost ?? _defaultRemoteHost(networkConfig),
       _remotePort = remotePort ?? networkConfig.daemonRpcPort;

  NetworkConfig get networkConfig => _networkConfig;
  ConnectionMode get mode => _mode;
  String get remoteHost => _remoteHost;
  int get remotePort => _remotePort;
  ConnectionEndpoints? get lastEndpoints => _last;
  bool get useLocalNode => _mode == ConnectionMode.local;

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

    final host = prefs.getString(_prefsHostKey) ?? '';
    final port = prefs.getInt(_prefsPortKey) ?? 0;
    final usable =
        host.isNotEmpty && port > 0 && networkConfig.accepts(host, port);
    _remoteHost = usable ? host : _defaultRemoteHost(networkConfig);
    _remotePort = usable ? port : _defaultRemotePort(networkConfig);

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
  }

  /// A node the user typed in is the only one asked; a seed has the other seeds
  /// behind it.
  @visibleForTesting
  ChainTarget chainTarget() {
    final testnet = networkConfig.isTestnet;
    if (useLocalNode) {
      return ChainTarget.local(
        port: networkConfig.daemonRpcPort,
        testnet: testnet,
      );
    }
    return ChainTarget.remote(
      host: _remoteHost,
      port: _remotePort,
      testnet: testnet,
      fallbackNodes: [
        if (networkConfig.isSeed(_remoteHost, _remotePort))
          for (final seed in networkConfig.seedNodes)
            if (seed != '$_remoteHost:$_remotePort') seed,
      ],
    );
  }

  /// Starts walletd for the current mode and points [rpcService] at it. A node
  /// that is down does not fail this: walletd keeps trying and reports it.
  Future<ConnectionEndpoints> connect() async {
    final target = chainTarget();
    final mode = _mode;
    debugPrint('[node] connecting: $mode ${target.host}:${target.port}');
    final error = await daemonManager.startAll(target);
    final endpoints = ConnectionEndpoints(
      mode: mode,
      walletPort: daemonManager.walletdPort,
      nodeHost: target.host,
      nodePort: target.port,
      hasWalletd: daemonManager.walletdInstalled,
      error: error,
    );
    rpcService.updateNode(endpoints.walletHost, port: endpoints.walletPort);
    _notify(endpoints);
    return endpoints;
  }

  /// User switches to built-in local node.
  Future<ConnectionEndpoints> switchToLocal() async {
    _mode = ConnectionMode.local;
    await _savePreferences();
    return connect();
  }

  /// User switches to the node at [address], "host" or "host:port". Throws
  /// [FormatException] when it cannot be one.
  Future<ConnectionEndpoints> switchToRemote(String address) async {
    final (host, port) = parseNodeAddress(address);
    _remoteHost = host;
    _remotePort = port;
    _mode = ConnectionMode.remote;
    await _savePreferences();
    return connect();
  }

  (String, int) parseNodeAddress(String address) {
    final parts = address.trim().split(':');
    if (parts.length > 2) {
      throw const FormatException('Enter the node as host:port');
    }
    final port = parts.length == 2
        ? int.tryParse(parts.last.trim())
        : networkConfig.daemonRpcPort;
    if (port == null || port < 1 || port > 65535) {
      throw const FormatException('The port must be from 1 to 65535');
    }
    final host = parts.first.trim();
    if (!_isValidRemoteHost(host)) {
      throw const FormatException('This is not a usable host name');
    }
    return (host, port);
  }

  /// Switches mainnet/testnet at runtime: retargets ports and seeds, persists
  /// the choice for the next launch, then reconnects.
  Future<ConnectionEndpoints> switchNetwork(NetworkConfig config) async {
    _networkConfig = config;
    daemonManager.fuegodPort = config.daemonRpcPort;
    daemonManager.walletdPort = config.walletRpcPort;
    rpcService.updateNetworkConfig(config);
    _remoteHost = _defaultRemoteHost(config);
    _remotePort = _defaultRemotePort(config);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefsNetworkKey,
      config.isTestnet ? 'testnet' : 'mainnet',
    );
    await _savePreferences();
    return connect();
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

  Future<void> disconnect() async {
    _last = null;
    await daemonManager.stopAll();
  }
}
