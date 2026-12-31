import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'daemon_event_bus.dart';
import 'walletd_auth.dart';
import '../models/network_config.dart';

/// Process supervisor for the backend daemons.
///
/// The app starts and watches fuego_walletd, which owns fuegod, and starts
/// xfg-swapd beside it.
/// Default ports: fuegod=18180, walletd=18189, swapd=18902.
class DaemonManager {
  static const List<Duration> defaultRestartDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  static const int _portSearchSpan = 20;
  static const int _failedRestartsBeforeFallback = 3;
  static const int _lostPollsBeforeRestart = 3;
  static const String _walletdName = 'fuego_walletd';
  static const Set<String> _swapdNames = {'xfg-swapd', 'swapd', 'swapxfg'};
  static const String _superseded = 'superseded by a newer start or stop';

  // ── Ports (configurable per network) ──────────────────────────────
  int fuegodPort;
  int walletdBasePort;

  /// Port walletd actually uses; 0 when no port in range is usable.
  int walletdPort;
  int swapdPort;

  final String? walletdBinaryOverride;
  final Future<String> Function() _authTokenPath;
  final List<Duration> restartDelays;
  final Duration readyTimeout;
  final Duration stopTimeout;
  final Duration monitorInterval;
  final Duration stableAfter;

  /// Called when walletd goes down, comes back, or moves a port outside a
  /// [startAll] call.
  void Function({required bool replaced})? onDaemonsChanged;

  /// Called once per start when the local node keeps failing.
  void Function()? onLocalNodeFailed;

  DaemonManager({
    NetworkConfig? config,
    this.walletdBinaryOverride,
    Future<String> Function()? authTokenPath,
    this.restartDelays = defaultRestartDelays,
    this.readyTimeout = const Duration(seconds: 15),
    this.stopTimeout = const Duration(seconds: 130),
    this.monitorInterval = const Duration(seconds: 3),
    this.stableAfter = const Duration(minutes: 10),
  }) : _authTokenPath = authTokenPath ?? WalletdAuth.tokenFilePath,
       fuegodPort = config?.daemonRpcPort ?? 18180,
       walletdBasePort = config?.walletRpcPort ?? 18189,
       walletdPort = config?.walletRpcPort ?? 18189,
       swapdPort = 18902;

  void useNetwork(NetworkConfig config) {
    fuegodPort = config.daemonRpcPort;
    walletdBasePort = config.walletRpcPort;
    walletdPort = config.walletRpcPort;
  }

  // ── Process handles ──────────────────────────────────────────────
  Process? _walletd;
  Process? _swapd;

  // ── External daemon detection (when user started daemons manually) ─
  bool _walletdExternallyRunning = false;
  bool _swapdExternallyRunning = false;

  // ── Binary paths ─────────────────────────────────────────────────
  String? _walletdBin;
  String? _swapdBin;

  // ── Android native library directory ────────────────────────────
  // Android has no subprocess-executable concept outside jniLibs — an
  // arbitrary bundled binary only becomes executable once extracted to
  // applicationInfo.nativeLibraryDir (see MainActivity.kt). Resolved once
  // per DaemonManager instance and cached; Dart has no built-in accessor
  // for this path, hence the platform channel.
  static const MethodChannel _nativeLibChannel = MethodChannel(
    'com.fuego.fuego_wallet/native_lib_dir',
  );
  String? _androidNativeLibDir;
  bool _androidNativeLibDirResolved = false;

  Future<void> _resolveAndroidNativeLibDir() async {
    if (!Platform.isAndroid || _androidNativeLibDirResolved) return;
    _androidNativeLibDirResolved = true;
    try {
      _androidNativeLibDir = await _nativeLibChannel.invokeMethod<String>(
        'getNativeLibraryDir',
      );
      debugPrint('[daemon] Android nativeLibraryDir: $_androidNativeLibDir');
    } catch (e) {
      debugPrint('[daemon] Failed to resolve Android nativeLibraryDir: $e');
    }
  }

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

  /// Node RPC port: walletd's report in local mode, the seed's in remote.
  int get chainPort =>
      _useLocalNode ? (_health?.nodeRpcPort ?? fuegodPort) : _remoteChainPort;

  /// Bumped by every [startAll] and [stopAll]; older work gives up on it.
  int _generation = 0;
  Future<void> _queue = Future<void>.value();
  bool _appExiting = false;
  bool _walletdUp = false;
  DateTime? _walletdUpSince;
  int _restartAttempt = 0;
  Timer? _restartTimer;
  Timer? _monitor;
  bool _polling = false;
  int _lostPolls = 0;
  bool _nodeFailureReported = false;

  _SwapdLaunch? _swapdLaunch;

  /// Unifyd event bus — single source of truth for daemon health.
  final DaemonEventBus eventBus = DaemonEventBus();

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

  // ── Ports and processes ──────────────────────────────────────────

  Future<bool> _isPortFree(int port) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      socket.destroy();
      return false;
    } catch (_) {}
    try {
      final server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await server.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _waitForFreePort(int port, Duration limit, int generation) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < limit && generation == _generation) {
      if (await _isPortFree(port)) return true;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return false;
  }

  /// Socket inodes listening on [port] in a `/proc/net/tcp` or `tcp6` table.
  @visibleForTesting
  static Set<String> procNetListenInodes(String table, int port) {
    final inodes = <String>{};
    for (final line in table.split('\n')) {
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length < 10 || fields[3] != '0A') continue;
      final local = int.tryParse(fields[1].split(':').last, radix: 16);
      if (local == port) inodes.add(fields[9]);
    }
    return inodes;
  }

  Future<int?> _findPidInProc(int port) async {
    final inodes = <String>{};
    for (final table in ['/proc/net/tcp', '/proc/net/tcp6']) {
      try {
        inodes.addAll(
          procNetListenInodes(await File(table).readAsString(), port),
        );
      } catch (_) {}
    }
    if (inodes.isEmpty) return null;
    final sockets = inodes.map((inode) => 'socket:[$inode]').toSet();
    await for (final entry in Directory('/proc').list()) {
      final pid = int.tryParse(p.basename(entry.path));
      if (pid == null) continue;
      try {
        await for (final fd in Directory(
          '${entry.path}/fd',
        ).list(followLinks: false)) {
          if (fd is Link && sockets.contains(await fd.target())) return pid;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Find PID of process listening on [port].
  Future<int?> _findPidOnPort(int port) async {
    try {
      if (Platform.isLinux || Platform.isAndroid) {
        return await _findPidInProc(port);
      }
      if (Platform.isMacOS) {
        final result = await Process.run('lsof', [
          '-ti',
          ':$port',
          '-sTCP:LISTEN',
        ]);
        final output = (result.stdout as String).trim();
        return int.tryParse(output.split('\n').first);
      }
      if (Platform.isWindows) {
        final result = await Process.run('netstat', ['-ano']);
        for (final line in (result.stdout as String).split('\n')) {
          final parts = line.trim().split(RegExp(r'\s+'));
          if (parts.length >= 5 &&
              parts[3] == 'LISTENING' &&
              parts[1].endsWith(':$port')) {
            return int.tryParse(parts.last);
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Executable name of [pid] without `.exe`; null when it cannot be read.
  Future<String?> _processName(int pid) async {
    try {
      String name;
      if (Platform.isLinux || Platform.isAndroid) {
        final target = await Link('/proc/$pid/exe').target();
        name = target.replaceFirst(RegExp(r' \(deleted\)$'), '');
      } else if (Platform.isWindows) {
        final result = await Process.run('tasklist', [
          '/FI',
          'PID eq $pid',
          '/FO',
          'CSV',
          '/NH',
        ]);
        name = (result.stdout as String).split(',').first.replaceAll('"', '');
      } else {
        final result = await Process.run('ps', ['-o', 'comm=', '-p', '$pid']);
        name = result.stdout as String;
      }
      name = name.trim().split(RegExp(r'[/\\]')).last.toLowerCase();
      return name.endsWith('.exe') ? name.substring(0, name.length - 4) : name;
    } catch (_) {
      return null;
    }
  }

  /// Stops the holder of [port] only when its executable is one of [names].
  /// Asks first, forces after [limit].
  Future<bool> _stopPortHolder(
    int port,
    Set<String> names,
    Duration limit,
    int generation,
  ) async {
    final pid = await _findPidOnPort(port);
    if (pid == null || pid < 100) return false;
    if (!names.contains(await _processName(pid))) return false;
    debugPrint('[daemon] stopping stale PID $pid on port $port');
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/F', '/PID', '$pid']);
    } else {
      Process.killPid(pid, ProcessSignal.sigterm);
    }
    if (await _waitForFreePort(port, limit, generation)) return true;
    if (generation != _generation || await _findPidOnPort(port) != pid) {
      return false;
    }
    Process.killPid(pid, ProcessSignal.sigkill);
    return _waitForFreePort(port, const Duration(seconds: 5), generation);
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
    String? androidNativeLibDir,
  }) {
    final file = executableName(base, os);
    const rustTargets = [
      'rust-fuego-wallet/target/release',
      'rust-fuego-wallet/target/debug',
    ];
    final developmentPaths = switch (base) {
      'fuegod' => [
        for (final dir in rustTargets) '$dir/$file',
        'fuego-suite/build/src/$file',
      ],
      'fuego_walletd' => [
        for (final dir in rustTargets) '$dir/$file',
        'fuego-suite/build/src/${executableName('walletd', os)}',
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
      if (os == 'android' &&
          androidNativeLibDir != null &&
          base == 'fuego_walletd')
        '$androidNativeLibDir/libfuego_walletd.so',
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
      androidNativeLibDir: _androidNativeLibDir,
    );
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  String? _findWalletdBinary() {
    if (walletdBinaryOverride != null) return walletdBinaryOverride;
    if (_walletdBin != null && File(_walletdBin!).existsSync()) {
      return _walletdBin;
    }
    return _walletdBin = _findBinary(_walletdName);
  }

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
      final uri = Uri.parse(url);
      final loopback =
          uri.host == '127.0.0.1' ||
          uri.host == 'localhost' ||
          uri.host == '::1';
      final healthToken = WalletdAuth.token;
      if (loopback && healthToken != null && healthToken.isNotEmpty) {
        req.headers.set('Authorization', 'Bearer $healthToken');
      }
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
    final swapdHealth = await _checkHealthDetailed(
      'http://127.0.0.1:$swapdPort/health',
    );
    final report = _health;
    var nodeOk = report?.nodeUp ?? false;
    String? nodeError;
    if (report != null && !report.isContract) {
      // A walletd without the health contract does not speak for a remote node.
      nodeOk = !_useLocalNode || report.legacyNodeOk == true;
    }
    if (_walletdUp && !nodeOk) nodeError = report?.lastError ?? report?.phase;
    final swapdOk = swapdHealth.ok;

    status.value = DaemonStatus(
      fuegodRunning: _walletdUp && nodeOk,
      walletdRunning: _walletdUp,
      swapdRunning: (_swapd != null || _swapdExternallyRunning) && swapdOk,
      fuegodError: nodeError,
      walletdError: daemonErrors['walletd'],
      swapdError:
          daemonErrors['swapd'] ??
          ((_swapd != null || _swapdExternallyRunning) && !swapdOk
              ? swapdHealth.error
              : null),
    );
  }

  // ── Start all daemons ────────────────────────────────────────────

  /// Start backend daemons.
  ///
  /// **Local mode** (`useLocalNode: true`):
  ///   fuego_walletd serve --local  (owns fuegod)
  ///
  /// **Remote mode** (`useLocalNode: false`):
  ///   fuego_walletd serve --daemon-host [daemonHost] --daemon-port [daemonPort]
  ///   Does NOT start a local fuegod — the proxy talks to the remote seed node.
  ///
  /// Swap daemon:
  /// - Go headless (`fuego-suite/swapxfg/xfg-swapd --headless`) when that binary is found
  /// - else C++ style `--swap-config … --service` when [swapConfigPath] is set
  ///
  /// walletd is supervised until [stopAll]: a failed start and any exit the app
  /// did not ask for are retried. Returns the error of this first attempt, null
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
    _appExiting = false;
    _cancelTimers();
    return _serialized(() async {
      if (generation != _generation) return _superseded;
      await _shutdownWalletd();
      errors.clear();
      daemonErrors.clear();
      _lastStartError = null;
      _swapdExternallyRunning = false;
      _useLocalNode = useLocalNode;
      _useTestnet = useTestnet;
      _chainHost = useLocalNode ? '127.0.0.1' : daemonHost;
      _remoteChainPort = daemonPort;
      _restartAttempt = 0;
      _nodeFailureReported = false;
      await _resolveAndroidNativeLibDir();
      debugPrint(
        '[daemon] starting ${useLocalNode ? "LOCAL" : "REMOTE"} '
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

      if (startSwapd) {
        await _launchSwapd(configPath: swapConfigPath, generation: generation);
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

  // ── walletd ──────────────────────────────────────────────────────

  Future<({bool ok, WalletdHealth? report})?> _fetchHealth(
    int port, {
    bool authorized = false,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/health'),
      );
      if (authorized) WalletdAuth.headers().forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 2));
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 2));
      final ok = resp.statusCode == 200;
      return (ok: ok, report: ok ? WalletdHealth.parse(body) : null);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Picks a port and adopts or spawns a walletd on it. Null on success.
  Future<String?> _launchWalletd(int generation) async {
    try {
      // Load before the probes: walletd rejects an unauthenticated call.
      await WalletdAuth.load();

      int? port;
      for (var offset = 0; offset <= _portSearchSpan; offset++) {
        final candidate = walletdBasePort + offset;
        if (await _isPortFree(candidate)) {
          port = candidate;
          break;
        }
        var holder = (await _fetchHealth(candidate))?.report;
        for (var retry = 0; holder == null && retry < 2; retry++) {
          if (await _processName(await _findPidOnPort(candidate) ?? -1) !=
              _walletdName) {
            break;
          }
          holder = (await _fetchHealth(candidate))?.report;
        }
        if (generation != _generation) return _superseded;
        if (holder != null && holder.isStopping) {
          // It is flushing the node's data: wait, never kill.
          walletdPort = candidate;
          if (!await _waitForFreePort(candidate, stopTimeout, generation)) {
            return 'the previous fuego_walletd is still stopping';
          }
          port = candidate;
          break;
        }
        if (holder != null && await _canAdopt(candidate, holder)) {
          if (generation != _generation) return _superseded;
          walletdPort = candidate;
          _walletdExternallyRunning = true;
          debugPrint('[daemon] using the walletd already on port $candidate');
          _markUp(holder, generation);
          return null;
        }
        if (await _stopPortHolder(
          candidate,
          {_walletdName},
          stopTimeout,
          generation,
        )) {
          port = candidate;
          break;
        }
        if (generation != _generation) return _superseded;
        debugPrint('[daemon] port $candidate is held by another program');
      }
      if (port == null) {
        walletdPort = 0;
        return 'ports $walletdBasePort to '
            '${walletdBasePort + _portSearchSpan} are all in use';
      }
      walletdPort = port;

      final binary = _findWalletdBinary();
      if (binary == null) return 'fuego_walletd is missing from this install';

      // clap: -P/--port global, then serve subcommand flags
      final args = <String>[
        '-P', port.toString(),
        'serve',
        '--daemon-host', _chainHost,
        '--daemon-port',
        (_useLocalNode ? fuegodPort : _remoteChainPort).toString(),
        // No wallet until the vault is unlocked; WalletCubit hands over its seed.
        '--await-wallet',
        // walletd stops cleanly when our end of its stdin closes.
        '--exit-with-parent',
        if (_useTestnet) '--testnet',
        if (_useLocalNode) '--local',
        '--auth-token-file', await _writeAuthTokenFile(),
      ];
      if (generation != _generation) return _superseded;

      debugPrint('[daemon] Starting fuego_walletd: $binary ${args.join(' ')}');
      final process = await Process.start(binary, args);
      _walletd = process;
      _watchWalletd(process, generation);
      if (_appExiting) {
        _closeStdin(process);
        return _superseded;
      }

      final watch = Stopwatch()..start();
      while (watch.elapsed < readyTimeout) {
        if (generation != _generation) return _superseded;
        if (!identical(_walletd, process)) {
          return daemonErrors['walletd'] ??
              'fuego_walletd exited during startup';
        }
        final report = (await _fetchHealth(port))?.report;
        if (generation != _generation) return _superseded;
        if (report != null &&
            !report.isStopping &&
            identical(_walletd, process)) {
          _markUp(report, generation);
          return null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await _shutdownWalletd();
      return 'fuego_walletd did not answer within '
          '${readyTimeout.inSeconds}s';
    } catch (e) {
      return 'fuego_walletd failed to start: $e';
    }
  }

  /// A running walletd is reused when it serves this mode and has a wallet
  /// slot; an older one serves a wallet of its own, not the vault.
  Future<bool> _canAdopt(int port, WalletdHealth holder) async {
    if (holder.isContract) {
      if (holder.nodeMode != (_useLocalNode ? 'local' : 'remote')) return false;
    } else if (_useLocalNode && holder.legacyNodeOk != true) {
      return false;
    }
    return _walletdHasWalletSlot(port);
  }

  /// Bearer token for the walletd API. Any local process can otherwise call
  /// every method while a wallet is open. It is passed by path, never by argv,
  /// so it does not show up in the process list (CWE-214).
  Future<String> _writeAuthTokenFile() async {
    final path = await _authTokenPath();
    final token = WalletdAuth.token;
    if (token == null || token.isEmpty) {
      throw StateError('walletd auth token required; refusing to start');
    }
    await File(path).writeAsString(token, flush: true);
    if (!Platform.isWindows) {
      final chmod = await Process.run('chmod', ['600', path]);
      final mode = (await FileStat.stat(path)).mode;
      if (chmod.exitCode != 0 || (mode & 0x1FF) != 0x180) {
        throw StateError('auth token file is not owner-only; refusing to start');
      }
    }
    return path;
  }

  void _watchWalletd(Process process, int generation) {
    if (kDebugMode) {
      process.stdout
          .transform<String>(utf8.decoder)
          .listen((l) => debugPrint('[walletd:out] $l'));
      process.stderr
          .transform<String>(utf8.decoder)
          .listen((l) => debugPrint('[walletd:err] $l'));
    } else {
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());
    }
    unawaited(process.stdin.done.then<void>((_) {}, onError: (Object _) {}));
    unawaited(
      process.exitCode.then((code) {
        debugPrint('[daemon] fuego_walletd exited with code $code');
        // A handle the app already released was stopped on request.
        if (!identical(_walletd, process)) return;
        _walletd = null;
        daemonErrors['walletd'] = 'exited with code $code';
        if (_walletdUp) _onWalletdLost(generation);
      }),
    );
  }

  void _markUp(WalletdHealth report, int generation) {
    _health = report;
    _walletdUp = true;
    _walletdUpSince = DateTime.now();
    _lostPolls = 0;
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
    if (generation != _generation) return;
    _scheduleRestart(generation);
    onDaemonsChanged?.call(replaced: false);
    unawaited(_updateStatus());
  }

  void _scheduleRestart(int generation) {
    if (generation != _generation) return;
    final delay =
        restartDelays[min(_restartAttempt, restartDelays.length - 1)];
    _restartAttempt++;
    _restartTimer?.cancel();
    _restartTimer = Timer(delay, () {
      unawaited(
        _serialized(() async {
          if (generation != _generation || _walletdUp) return;
          final error = await _launchWalletd(generation);
          if (generation != _generation) return;
          if (error != null) {
            daemonErrors['walletd'] = error;
            _scheduleRestart(generation);
            return;
          }
          await _retargetSwapd(generation);
          if (generation != _generation) return;
          _startEventBus();
          await _updateStatus();
          onDaemonsChanged?.call(replaced: true);
        }),
      );
    });
  }

  Future<void> _poll(int generation) async {
    if (_polling || generation != _generation || !_walletdUp) return;
    _polling = true;
    try {
      final port = walletdPort;
      final answer = await _fetchHealth(port, authorized: true);
      if (generation != _generation || !_walletdUp) return;
      final report = answer?.report;
      if (report == null) {
        // An adopted walletd has no exit handle: a free port means it is gone.
        if (_walletd == null &&
            ++_lostPolls >= _lostPollsBeforeRestart &&
            await _isPortFree(port) &&
            generation == _generation) {
          _walletdExternallyRunning = false;
          _onWalletdLost(generation);
        }
        return;
      }
      _lostPolls = 0;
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
          report.restarts >= _failedRestartsBeforeFallback) {
        _nodeFailureReported = true;
        onLocalNodeFailed?.call();
      }
    } finally {
      _polling = false;
    }
  }

  /// True when the walletd on [port] implements wallet_status (and so
  /// open_wallet/close_wallet).
  Future<bool> _walletdHasWalletSlot(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/json_rpc'),
      );
      req.headers.contentType = ContentType.json;
      // Without the token these probes get 401 from a walletd we started
      // ourselves, the app then judges its own healthy daemon "stale" and kills
      // it on every relaunch.
      final probeToken = WalletdAuth.token;
      if (probeToken != null && probeToken.isNotEmpty) {
        req.headers.set('Authorization', 'Bearer $probeToken');
      }
      req.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'wallet_status',
          'params': <String, dynamic>{},
        }),
      );
      final resp = await req.close().timeout(const Duration(seconds: 2));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != 200) return false;
      final data = jsonDecode(body);
      return data is Map<String, dynamic> && data['result'] is Map;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _probeJsonRpcReady(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/json_rpc'),
      );
      req.headers.contentType = ContentType.json;
      // Without the token these probes get 401 from a walletd we started
      // ourselves, the app then judges its own healthy daemon "stale" and kills
      // it on every relaunch.
      final probeToken = WalletdAuth.token;
      if (probeToken != null && probeToken.isNotEmpty) {
        req.headers.set('Authorization', 'Bearer $probeToken');
      }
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

  /// Starts xfg-swapd only, against the node of the last [startAll]. walletd
  /// and the node mode are left as they are.
  Future<String?> startSwapdOnly({String? configPath, bool useTestnet = false}) {
    final generation = _generation;
    return _serialized(() async {
      if (generation != _generation) return _superseded;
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

    if (!await _isPortFree(swapdPort) &&
        !await _stopPortHolder(
          swapdPort,
          _swapdNames,
          const Duration(seconds: 5),
          generation,
        )) {
      return 'Port $swapdPort is occupied by another program';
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
    await _launchSwapd(
      configPath: launch.configPath,
      generation: generation,
    );
  }

  // ── Stop all daemons ─────────────────────────────────────────────

  void _cancelTimers() {
    _restartTimer?.cancel();
    _restartTimer = null;
    _monitor?.cancel();
    _monitor = null;
    _walletdUp = false;
    _health = null;
    _walletdExternallyRunning = false;
  }

  void _closeStdin(Process process) {
    unawaited(
      process.stdin.close().then<void>((_) {}, onError: (Object _) {}),
    );
  }

  /// Closes walletd's stdin and waits for it to stop its node and exit.
  Future<void> _shutdownWalletd() async {
    final process = _walletd;
    _walletd = null;
    _walletdUp = false;
    _monitor?.cancel();
    if (process == null) return;
    _closeStdin(process);
    await process.exitCode.timeout(
      stopTimeout,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
    debugPrint('[daemon] fuego_walletd stopped');
  }

  /// Stops everything this app started. With [appExiting] it only signals the
  /// daemons and returns at once; walletd finishes on its own.
  Future<void> stopAll({bool appExiting = false}) {
    final generation = ++_generation;
    _cancelTimers();
    eventBus.stop();
    if (appExiting) {
      _appExiting = true;
      final walletd = _walletd;
      _walletd = null;
      if (walletd != null) _closeStdin(walletd);
      _swapd?.kill(ProcessSignal.sigterm);
      _swapd = null;
      return Future<void>.value();
    }
    return _serialized(() async {
      await _stopSwapdProcess();
      await _shutdownWalletd();
      _swapdExternallyRunning = false;
      if (generation == _generation) await _updateStatus();
    });
  }

  Future<void> stopSwapd() => _serialized(() async {
    await _stopSwapdProcess();
    await _updateStatus();
  });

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

  /// True when walletd answers its health check.
  bool get walletdRunning => _walletdUp;
  bool get swapdRunning => _swapd != null || _swapdExternallyRunning;

  bool get allRunning => walletdRunning;
  bool get anyRunning =>
      _walletd != null ||
      _swapd != null ||
      _walletdExternallyRunning ||
      _swapdExternallyRunning;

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
