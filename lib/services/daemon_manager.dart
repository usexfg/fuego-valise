import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'daemon_event_bus.dart';
import 'swap_config_service.dart';
import 'walletd_auth.dart';
import 'walletd_service.dart';
import '../models/network_config.dart';

/// Runs the backend: the wallet service inside the app, which owns fuegod,
/// and xfg-swapd beside it on desktop when swaps are set up.
class DaemonManager {
  static const List<Duration> defaultRestartDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  static const int _failedAttemptsBeforeFallback = 3;
  static const String _superseded = 'superseded by a newer start or stop';

  int fuegodPort;

  /// Port the wallet service listens on; 0 while it is not running.
  int walletdPort;
  int swapdPort;

  final WalletdService service;
  final Future<String> Function() _dataDir;
  final Future<String> Function() _swapConfig;
  final bool isPhone;
  final List<Duration> restartDelays;

  /// Longest wait for the node to stop when the mode changes.
  final Duration stopTimeout;
  final Duration exitTimeout;
  final Duration monitorInterval;
  final Duration stableAfter;

  /// Called when the wallet service goes down, comes back, or moves a port
  /// outside a [startAll] call.
  void Function({required bool replaced})? onDaemonsChanged;

  /// Called once per start when the local node keeps failing.
  void Function()? onLocalNodeFailed;

  DaemonManager({
    NetworkConfig? config,
    this.service = const FfiWalletdService(),
    Future<String> Function()? dataDir,
    Future<String> Function()? swapConfig,
    bool? isPhone,
    this.restartDelays = defaultRestartDelays,
    this.stopTimeout = const Duration(seconds: 130),
    this.exitTimeout = const Duration(seconds: 2),
    this.monitorInterval = const Duration(seconds: 3),
    this.stableAfter = const Duration(minutes: 10),
  }) : _dataDir = dataDir ?? _defaultDataDir,
       _swapConfig = swapConfig ?? SwapConfigService().configPath,
       isPhone = isPhone ?? (Platform.isAndroid || Platform.isIOS),
       fuegodPort = config?.daemonRpcPort ?? 18180,
       walletdPort = config?.walletRpcPort ?? 18189,
       swapdPort = 18902;

  void useNetwork(NetworkConfig config) => fuegodPort = config.daemonRpcPort;

  /// Where the walletd process kept its state, so existing wallets open.
  @visibleForTesting
  static String? desktopDataDir(String os, Map<String, String> env) {
    final home = env['HOME'];
    final xdg = env['XDG_DATA_HOME'];
    final local = env['LOCALAPPDATA'];
    return switch (os) {
      'linux' when xdg != null && xdg.startsWith('/') => '$xdg/fuego-wallet',
      'linux' when home != null => '$home/.local/share/fuego-wallet',
      'macos' when home != null =>
        '$home/Library/Application Support/org.usexfg.fuego-wallet',
      'windows' when local != null => '$local\\usexfg\\fuego-wallet\\data',
      _ => null,
    };
  }

  static Future<String> _defaultDataDir() async {
    final desktop = desktopDataDir(
      Platform.operatingSystem,
      Platform.environment,
    );
    if (desktop != null) return desktop;
    return p.join((await getApplicationSupportDirectory()).path, 'walletd');
  }

  Process? _swapd;
  bool _swapdExternallyRunning = false;
  String? _swapdBin;

  // ── State ────────────────────────────────────────────────────────
  final List<String> errors = [];
  final ValueNotifier<DaemonStatus> status = ValueNotifier(DaemonStatus());

  /// Last health report of the walletd this app is using.
  WalletdHealth? _health;
  WalletdHealth? get walletdHealth => _health;

  /// Mode of the last [startAll].
  bool _useLocalNode = true;
  bool _useTestnet = false;
  String _chainHost = '127.0.0.1';
  int _remoteChainPort = 18180;

  /// Node RPC port: the service's report in local mode, the seed's in remote.
  int get chainPort =>
      _useLocalNode ? (_health?.nodeRpcPort ?? fuegodPort) : _remoteChainPort;

  /// Bumped by every [startAll] and [stopAll]; older work gives up on it.
  int _generation = 0;
  Future<void> _queue = Future<void>.value();
  Future<void>? _exit;
  bool _started = false;
  bool _walletdUp = false;
  DateTime? _walletdUpSince;
  int _restartAttempt = 0;
  Timer? _restartTimer;
  Timer? _monitor;
  bool _polling = false;
  bool _nodeFailureReported = false;

  _SwapdLaunch? _swapdLaunch;

  /// The user stopped swapd; only they start it again this session.
  bool _swapdStopped = false;

  /// Unifyd event bus — single source of truth for daemon health.
  late final DaemonEventBus eventBus = DaemonEventBus(watchSwaps: !isPhone);

  /// Human-readable error from last `startAll()` call.
  String? _lastStartError;
  String? get lastStartError => _lastStartError;

  /// Detailed per-daemon startup error messages.
  final Map<String, String> daemonErrors = {};

  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _queue.then((_) => operation());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  // ── Binary discovery ─────────────────────────────────────────────

  @visibleForTesting
  static String executableName(String base, String os) =>
      os == 'windows' ? '$base.exe' : base;

  /// Where to look for the backend binary [base] on [os], best first.
  @visibleForTesting
  static List<String> binaryCandidates(
    String base, {
    required String os,
    required String executableDir,
    required String bundleDir,
    required String workingDir,
  }) {
    final file = executableName(base, os);
    final developmentPaths = switch (base) {
      'fuegod' => [
        'rust-fuego-wallet/target/release/$file',
        'rust-fuego-wallet/target/debug/$file',
        'fuego-suite/build/src/$file',
      ],
      'xfg-swapd' => [
        'fuego-suite/swapxfg/$file',
        'fuego-suite/build/release/bin/$file',
        'build/release/src/$file',
        file,
        'fuego-suite/build/src/$file',
        'fuego-suite/build/release/src/$file',
      ],
      _ => <String>[],
    };
    return [
      '$executableDir/$file',
      if (os == 'macos') '$bundleDir/Resources/bin/$file',
      for (final path in developmentPaths) '$workingDir/$path',
    ];
  }

  String? _findBinary(String base) {
    final exe = File(Platform.resolvedExecutable);
    final candidates = binaryCandidates(
      base,
      os: Platform.operatingSystem,
      executableDir: exe.parent.path,
      bundleDir: exe.parent.parent.parent.path,
      workingDir: Directory.current.path,
    );
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  /// The expected bundle path when absent, so the service can name the fault.
  String _fuegodPath() =>
      _findBinary('fuegod') ??
      p.join(
        File(Platform.resolvedExecutable).parent.path,
        executableName('fuegod', Platform.operatingSystem),
      );

  String? _findSwapdBinary() {
    if (_swapdBin != null && File(_swapdBin!).existsSync()) return _swapdBin;
    return _swapdBin = _findBinary('xfg-swapd');
  }

  /// True when binary is the Go swapxfg headless control API (not C++ --service).
  bool _isGoSwapd(String binary) {
    final name = p.basenameWithoutExtension(binary).toLowerCase();
    if (name == 'swapxfg') return true;
    // Built Go binary is often named xfg-swapd but rejects --service.
    return binary.contains('${p.separator}swapxfg${p.separator}');
  }

  // ── Health checks ────────────────────────────────────────────────

  Future<bool> _checkHealth(
    String url, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final result = await _checkHealthDetailed(url, timeout: timeout);
    return result.ok;
  }

  Future<_HealthResult> _checkHealthDetailed(
    String url, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(timeout);
      await resp.drain<void>();
      if (resp.statusCode == 200) return _HealthResult.ok();
      return _HealthResult.error('HTTP ${resp.statusCode}');
    } on SocketException catch (e) {
      if (e.osError?.errorCode == 61 ||
          e.message.contains('Connection refused')) {
        return _HealthResult.error('Connection refused');
      }
      if (e.osError?.errorCode == 60 ||
          e.message.contains('ETIMEDOUT') ||
          e.message.contains('timed out')) {
        return _HealthResult.error('Connection timed out');
      }
      return _HealthResult.error(
        e.message.length > 80 ? '${e.message.substring(0, 77)}...' : e.message,
      );
    } on TimeoutException {
      return _HealthResult.error('Connection timed out');
    } catch (e) {
      final msg = e.toString();
      return _HealthResult.error(
        msg.length > 80 ? '${msg.substring(0, 77)}...' : msg,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _updateStatus() async {
    final swapdHealth = isPhone
        ? null
        : await _checkHealthDetailed('http://127.0.0.1:$swapdPort/health');
    final report = _health;
    final nodeOk = report?.nodeUp ?? false;
    String? nodeError;
    if (_walletdUp && !nodeOk) nodeError = report?.lastError ?? report?.phase;
    final swapdOk = swapdHealth?.ok ?? false;

    status.value = DaemonStatus(
      fuegodRunning: _walletdUp && nodeOk,
      walletdRunning: _walletdUp,
      swapdRunning: (_swapd != null || _swapdExternallyRunning) && swapdOk,
      fuegodError: nodeError,
      walletdError: daemonErrors['walletd'],
      swapdError:
          daemonErrors['swapd'] ??
          ((_swapd != null || _swapdExternallyRunning) && !swapdOk
              ? swapdHealth?.error
              : null),
    );
  }

  // ── Start all daemons ────────────────────────────────────────────

  /// Start backend daemons.
  ///
  /// In local mode the wallet service owns a fuegod child; in remote mode it
  /// talks to [daemonHost]:[daemonPort]. Phones are always remote.
  ///
  /// Swap daemon:
  /// - Go headless (`fuego-suite/swapxfg/xfg-swapd --headless`) when that binary is found
  /// - else C++ style `--swap-config … --service` when [swapConfigPath] is set
  ///
  /// The service is supervised until [stopAll]: a failed start and a lost
  /// listener are retried. Returns the error of this first attempt, null
  /// on success.
  Future<String?> startAll({
    bool useLocalNode = true,
    bool useTestnet = false,
    String? swapConfigPath,
    String daemonHost = '127.0.0.1',
    int daemonPort = 18180,
    bool startSwapd = true,
  }) {
    final generation = ++_generation;
    _exit = null;
    _cancelTimers();
    return _serialized(() async {
      if (generation != _generation) return _superseded;
      await _stopService(stopTimeout);
      if (generation != _generation) return _superseded;
      errors.clear();
      daemonErrors.clear();
      _lastStartError = null;
      _swapdExternallyRunning = false;
      _useLocalNode = useLocalNode && !isPhone;
      _useTestnet = useTestnet;
      _chainHost = _useLocalNode ? '127.0.0.1' : daemonHost;
      _remoteChainPort = daemonPort;
      _restartAttempt = 0;
      _nodeFailureReported = false;
      debugPrint(
        '[daemon] starting ${_useLocalNode ? "LOCAL" : "REMOTE"} '
        'chain=$_chainHost:$daemonPort testnet=$useTestnet',
      );

      final walletdErr = await _launchWalletd(generation);
      if (generation != _generation) return _superseded;
      if (walletdErr != null) {
        errors.add('fuego_walletd: $walletdErr');
        daemonErrors['walletd'] = walletdErr;
        _lastStartError = 'walletd: $walletdErr';
        _scheduleRestart(generation);
      }

      // Swaps run only on desktop, once they are set up.
      if (startSwapd && !isPhone && !_swapdStopped) {
        final config = swapConfigPath ?? await _savedSwapConfig();
        if (config != null && generation == _generation) {
          await _launchSwapd(configPath: config, generation: generation);
        }
        if (generation != _generation) return _superseded;
      }

      await _updateStatus();

      // Always start event bus so externally-started daemons are detected
      _startEventBus();

      return walletdErr;
    });
  }

  void _startEventBus() {
    eventBus.start(
      fuegodPort: chainPort,
      walletdPort: walletdPort,
      swapdPort: swapdPort,
      fuegodHost: _chainHost,
    );
  }

  /// The swap config the user saved; null when swaps are not set up.
  Future<String?> _savedSwapConfig() async {
    try {
      final path = await _swapConfig();
      return File(path).existsSync() ? path : null;
    } catch (_) {
      return null;
    }
  }

  // ── Wallet service ───────────────────────────────────────────────

  Future<String?> _launchWalletd(int generation) async {
    try {
      final config = <String, Object?>{
        'data_dir': await _dataDir(),
        'mode': _useLocalNode ? 'local' : 'remote',
        'remote_host': _useLocalNode ? '' : _chainHost,
        'remote_port': _useLocalNode ? 0 : _remoteChainPort,
        'testnet': _useTestnet,
        if (_useLocalNode) 'fuegod_path': _fuegodPath(),
      };
      var reply = await service.start(config);
      // A service left by an earlier Dart isolate runs an old config.
      if (reply['error'] == 'already running') {
        await service.stop(stopTimeout);
        reply = await service.start(config);
      }
      _started = reply['ok'] == true;
      if (!_started) {
        walletdPort = 0;
        return '${reply['error'] ?? 'wallet service did not start'}';
      }
      if (!_accept(reply)) return 'wallet service gave no port or token';
      final status = await service.status();
      if (generation != _generation) return _superseded;
      _markUp(WalletdHealth.fromMap(status), generation);
      return null;
    } catch (e) {
      walletdPort = 0;
      return 'wallet service failed to start: $e';
    }
  }

  /// Takes the port and token of a `start` or `relisten` reply.
  bool _accept(Map<String, dynamic> reply) {
    final port = reply['port'];
    final token = reply['token'];
    if (reply['ok'] != true || port is! int || token is! String) return false;
    walletdPort = port;
    WalletdAuth.use(token);
    return true;
  }

  Future<void> _stopService(Duration wait) async {
    _walletdUp = false;
    if (!_started) return;
    _started = false;
    try {
      await service.stop(wait);
    } catch (e) {
      debugPrint('[daemon] wallet service stop failed: $e');
    }
    WalletdAuth.use(null);
  }

  void _markUp(WalletdHealth? report, int generation) {
    _health = report;
    _walletdUp = true;
    _walletdUpSince = DateTime.now();
    daemonErrors.remove('walletd');
    _lastStartError = null;
    _monitor?.cancel();
    _monitor = Timer.periodic(monitorInterval, (_) => _poll(generation));
  }

  void _onWalletdLost(int generation) {
    final upSince = _walletdUpSince;
    if (upSince != null && DateTime.now().difference(upSince) >= stableAfter) {
      _restartAttempt = 0;
    }
    _walletdUp = false;
    _health = null;
    _monitor?.cancel();
    daemonErrors['walletd'] = 'wallet service stopped listening';
    // Another program may take the old port; send it nothing.
    walletdPort = 0;
    _scheduleRestart(generation);
    onDaemonsChanged?.call(replaced: false);
    unawaited(_updateStatus());
  }

  void _scheduleRestart(int generation) {
    if (generation != _generation) return;
    final delay = restartDelays[min(_restartAttempt, restartDelays.length - 1)];
    // Rebinding keeps the node and the open wallet; try it once first.
    final rebind = _started && _restartAttempt == 0;
    _restartAttempt++;
    _restartTimer?.cancel();
    _restartTimer = Timer(delay, () {
      unawaited(_serialized(() => _restart(generation, rebind: rebind)));
    });
  }

  Future<void> _restart(int generation, {required bool rebind}) async {
    if (generation != _generation || _walletdUp) return;
    var rebound = false;
    if (rebind) {
      try {
        rebound = _accept(await service.relisten());
        if (rebound) {
          final status = await service.status();
          if (generation != _generation) return;
          _markUp(WalletdHealth.fromMap(status), generation);
        }
      } catch (e) {
        debugPrint('[daemon] relisten failed: $e');
      }
    }
    if (generation != _generation) return;
    if (!rebound) {
      await _stopService(stopTimeout);
      if (generation != _generation) return;
      final error = await _launchWalletd(generation);
      if (generation != _generation) return;
      if (error != null) {
        daemonErrors['walletd'] = error;
        _scheduleRestart(generation);
        return;
      }
    }
    await _retargetSwapd(generation);
    if (generation != _generation) return;
    _startEventBus();
    await _updateStatus();
    onDaemonsChanged?.call(replaced: true);
  }

  /// A phone may close the listener while the app is suspended.
  Future<void> resume() {
    final generation = _generation;
    return _serialized(() async {
      if (generation != _generation || !_started) return;
      try {
        if ((await service.status())['listening'] == true) return;
      } catch (_) {}
      _restartTimer?.cancel();
      _monitor?.cancel();
      _walletdUp = false;
      await _restart(generation, rebind: true);
    });
  }

  Future<void> _poll(int generation) async {
    if (_polling || generation != _generation || !_walletdUp) return;
    _polling = true;
    try {
      Map<String, dynamic> status;
      try {
        status = await service.status();
      } catch (e) {
        status = const {'listening': false};
      }
      if (generation != _generation || !_walletdUp) return;
      if (status['listening'] != true) {
        _onWalletdLost(generation);
        return;
      }
      final report = WalletdHealth.fromMap(status);
      if (report == null) return;
      final previousPort = chainPort;
      final previousPhase = _health?.phase;
      _health = report;
      if (chainPort != previousPort) {
        _startEventBus();
        onDaemonsChanged?.call(replaced: false);
        await _serialized(() => _retargetSwapd(generation));
      }
      if (report.phase != previousPhase) await _updateStatus();
      if (_useLocalNode &&
          !_nodeFailureReported &&
          report.phase == 'degraded' &&
          report.consecutiveFailures >= _failedAttemptsBeforeFallback) {
        _nodeFailureReported = true;
        onLocalNodeFailed?.call();
      }
    } finally {
      _polling = false;
    }
  }

  Future<bool> _probeJsonRpcReady(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/json_rpc'),
      );
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'getinfo',
          'params': <String, dynamic>{},
        }),
      );
      final resp = await req.close().timeout(const Duration(seconds: 2));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  // ── xfg-swapd ────────────────────────────────────────────────────

  Future<bool> _isPortTaken(int port) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Starts xfg-swapd only, against the node of the last [startAll]. walletd
  /// and the node mode are left as they are.
  Future<String?> startSwapdOnly({
    String? configPath,
    bool useTestnet = false,
  }) {
    final generation = _generation;
    _swapdStopped = false;
    return _serialized(() async {
      if (generation != _generation) return _superseded;
      if (isPhone) return 'Swaps run on desktop only';
      _useTestnet = useTestnet;
      daemonErrors.remove('swapd');
      final error = await _launchSwapd(
        configPath: configPath,
        generation: generation,
      );
      await _updateStatus();
      return error;
    });
  }

  Future<String?> _launchSwapd({
    String? configPath,
    required int generation,
    bool restartOnCrash = true,
  }) async {
    String? error;
    try {
      error = await _startSwapd(configPath, generation, restartOnCrash);
    } catch (e) {
      error = 'Failed to start: $e';
    }
    if (error != null && generation == _generation) {
      errors.add('xfg-swapd: $error');
      daemonErrors['swapd'] = error;
      debugPrint('[daemon] xfg-swapd failed (non-fatal): $error');
    }
    return error;
  }

  Future<String?> _startSwapd(
    String? configPath,
    int generation,
    bool restartOnCrash,
  ) async {
    // Detect externally-started swapd
    final alreadyRunning =
        await _probeJsonRpcReady(swapdPort) ||
        await _checkHealth(
          'http://127.0.0.1:$swapdPort/health',
          timeout: const Duration(seconds: 2),
        );
    if (alreadyRunning) {
      _swapdExternallyRunning = _swapd == null;
      debugPrint('[daemon] xfg-swapd already running on port $swapdPort');
      return null;
    }
    await _stopSwapdProcess();

    final binary = _findSwapdBinary();
    if (binary == null) return 'xfg-swapd binary not found';

    if (await _isPortTaken(swapdPort)) {
      return 'Port $swapdPort is occupied by a program that does not answer';
    }

    final launch = _SwapdLaunch(configPath, chainPort, walletdPort);
    final List<String> args;
    if (_isGoSwapd(binary)) {
      // Go swapxfg headless control API (--headless-port, default probe 18902)
      args = [
        '--headless',
        '--headless-port',
        swapdPort.toString(),
        '--daemon',
        'http://$_chainHost:${launch.chainPort}',
        '--wallet',
        'http://127.0.0.1:${launch.walletPort}',
        '--no-bridge',
        '--no-bch',
      ];
      // Do not pass bare --testnet: it overrides --daemon/--wallet to hard-coded ports.
    } else if (configPath != null && File(configPath).existsSync()) {
      args = ['--swap-config', configPath, '--service'];
    } else {
      return 'xfg-swapd needs Go headless binary (fuego-suite/swapxfg/xfg-swapd) '
          'or a C++ --swap-config file';
    }
    if (generation != _generation) return _superseded;

    debugPrint('[daemon] Starting xfg-swapd: $binary ${args.join(' ')}');
    final process = await Process.start(binary, args);
    _swapd = process;
    _swapdLaunch = launch;
    if (kDebugMode) {
      process.stdout
          .transform<String>(utf8.decoder)
          .listen((l) => debugPrint('[swapd:out] $l'));
      process.stderr
          .transform<String>(utf8.decoder)
          .listen((l) => debugPrint('[swapd:err] $l'));
    } else {
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());
    }
    unawaited(
      process.exitCode.then((code) {
        debugPrint('[daemon] xfg-swapd exited with code $code');
        if (!identical(_swapd, process)) return;
        _swapd = null;
        // Crash-only auto-restart: the swap daemon occasionally dies when a
        // dependency (wallet proxy) bounces mid-handshake.
        if (!restartOnCrash || code == 0) return;
        Future<void>.delayed(const Duration(seconds: 3), () {
          unawaited(
            _serialized(() async {
              if (generation != _generation || _swapd != null) return;
              if (_swapdLaunch == null) return;
              await _launchSwapd(
                configPath: configPath,
                generation: generation,
                restartOnCrash: false,
              );
            }),
          );
        });
      }),
    );

    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (generation != _generation) return _superseded;
      if (!identical(_swapd, process)) {
        return 'xfg-swapd exited during startup';
      }
      // Prefer /health; Go headless also serves /status
      if (await _checkHealth(
            'http://127.0.0.1:$swapdPort/health',
            timeout: const Duration(seconds: 2),
          ) ||
          await _checkHealth(
            'http://127.0.0.1:$swapdPort/status',
            timeout: const Duration(seconds: 2),
          )) {
        debugPrint('[daemon] xfg-swapd ready on port $swapdPort');
        return null;
      }
    }
    return 'xfg-swapd not ready after 20s';
  }

  /// Restarts our xfg-swapd when the node or walletd port it was given moved.
  Future<void> _retargetSwapd(int generation) async {
    final launch = _swapdLaunch;
    if (_swapd == null || launch == null || generation != _generation) return;
    if (launch.chainPort == chainPort && launch.walletPort == walletdPort) {
      return;
    }
    await _stopSwapdProcess();
    await _launchSwapd(configPath: launch.configPath, generation: generation);
  }

  // ── Stop all daemons ─────────────────────────────────────────────

  void _cancelTimers() {
    _restartTimer?.cancel();
    _restartTimer = null;
    _monitor?.cancel();
    _monitor = null;
    _walletdUp = false;
    _health = null;
  }

  /// Stops everything this app started. With [appExiting] it waits only
  /// [exitTimeout]; fuegod finishes saving by itself.
  Future<void> stopAll({bool appExiting = false}) {
    if (appExiting && _exit != null) return _exit!;
    final generation = ++_generation;
    _cancelTimers();
    eventBus.stop();
    if (appExiting) {
      _swapd?.kill(ProcessSignal.sigterm);
      _swapd = null;
      // A slow mode switch ahead in the queue must not hold the window open.
      return _exit = _serialized(
        () => _stopService(exitTimeout),
      ).timeout(exitTimeout * 2, onTimeout: () {});
    }
    return _serialized(() async {
      await _stopSwapdProcess();
      await _stopService(stopTimeout);
      _swapdExternallyRunning = false;
      if (generation == _generation) await _updateStatus();
    });
  }

  Future<void> stopSwapd() {
    _swapdStopped = true;
    return _serialized(() async {
      _swapdLaunch = null;
      await _stopSwapdProcess();
      await _updateStatus();
    });
  }

  Future<void> _stopSwapdProcess() async {
    final process = _swapd;
    _swapd = null;
    if (process == null) return;
    process.kill(ProcessSignal.sigterm);
    await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
    debugPrint('[daemon] xfg-swapd stopped');
  }

  // ── Convenience getters ──────────────────────────────────────────

  /// The app no longer starts `unified`.
  bool get unifiedRunning => false;
  bool get fuegodRunning => status.value.fuegodRunning;

  /// True while the wallet service is listening.
  bool get walletdRunning => _walletdUp;
  bool get swapdRunning => _swapd != null || _swapdExternallyRunning;

  bool get allRunning => walletdRunning;
  bool get anyRunning => _walletdUp || swapdRunning;

  void dispose() {
    _generation++;
    _cancelTimers();
    status.dispose();
    eventBus.stop();
  }
}

class _SwapdLaunch {
  final String? configPath;
  final int chainPort;
  final int walletPort;

  const _SwapdLaunch(this.configPath, this.chainPort, this.walletPort);
}

/// Snapshot of daemon health status.
class DaemonStatus {
  final bool fuegodRunning;
  final bool walletdRunning;
  final bool swapdRunning;
  final String? fuegodError;
  final String? walletdError;
  final String? swapdError;

  const DaemonStatus({
    this.fuegodRunning = false,
    this.walletdRunning = false,
    this.swapdRunning = false,
    this.fuegodError,
    this.walletdError,
    this.swapdError,
  });

  bool get hasErrors =>
      fuegodError != null || walletdError != null || swapdError != null;
  bool get allHealthy => fuegodRunning && walletdRunning && swapdRunning;

  /// Human-readable status summary for UI display.
  String get displayText {
    final parts = <String>[];
    if (!fuegodRunning) parts.add('Node: ${fuegodError ?? "offline"}');
    if (!walletdRunning) parts.add('Wallet: ${walletdError ?? "offline"}');
    if (!swapdRunning) parts.add('Swap: ${swapdError ?? "offline"}');
    return parts.join(' \u2022 ');
  }

  String? get summary {
    final running = [
      if (fuegodRunning) 'fuegod',
      if (walletdRunning) 'walletd',
      if (swapdRunning) 'swapd',
    ];
    final stopped = [
      if (!fuegodRunning) 'fuegod',
      if (!walletdRunning) 'walletd',
      if (!swapdRunning) 'swapd',
    ];
    if (running.isEmpty) return 'All daemons stopped';
    if (stopped.isEmpty) return 'All daemons running';
    return '${running.join(", ")} running, ${stopped.join(", ")} stopped';
  }
}

class _HealthResult {
  final bool ok;
  final String? error;
  _HealthResult.ok() : ok = true, error = null;
  _HealthResult.error(this.error) : ok = false;
}
