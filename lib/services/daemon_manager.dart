import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/network_config.dart';
import 'daemon_event_bus.dart';
import 'port_holder.dart';
import 'supervised_process.dart';
import 'swap_config_service.dart';
import 'walletd_auth.dart';

/// The node walletd follows.
class ChainTarget {
  const ChainTarget.local({required this.port, required this.testnet})
    : host = '127.0.0.1',
      isLocal = true,
      fallbackNodes = const [];

  const ChainTarget.remote({
    required this.host,
    required this.port,
    required this.testnet,
    this.fallbackNodes = const [],
  }) : isLocal = false;

  final String host;
  final int port;
  final bool testnet;

  /// walletd runs fuegod itself.
  final bool isLocal;

  /// host:port of the nodes walletd moves to when this one stops answering.
  final List<String> fallbackNodes;
}

/// Runs the daemons the app needs: fuego_walletd, which runs fuegod itself in
/// local mode, and xfg-swapd once cross-chain swaps are set up.
class DaemonManager {
  DaemonManager({
    NetworkConfig? config,
    SwapConfigService? swapConfig,
    DaemonEventBus? eventBus,
    this.walletdBinary,
  }) : fuegodPort = (config ?? NetworkConfig.mainnet).daemonRpcPort,
       walletdPort = (config ?? NetworkConfig.mainnet).walletRpcPort,
       _swapConfig = swapConfig ?? SwapConfigService(),
       eventBus = eventBus ?? DaemonEventBus() {
    this.eventBus
      ..walletdFailure = (() =>
          _walletd.failure ??
          _walletdSetupError ??
          (_walletd.holdsItsPort ? null : 'starting'))
      ..swapdFailure = (() => _swapd.failure ?? _swapdSetupError)
      ..swapdWanted = (() => _swapd.isWanted || _swapdSetupError != null);
    WalletdAuth.walletdHoldsItsPort = () => _walletd.holdsItsPort;
    _walletd.onChange = _lookSoon;
    _swapd.onChange = _lookSoon;
  }

  /// walletd stops its fuegod before it ends, and fuegod writes its chain then.
  static const _walletdGrace = Duration(seconds: 70);
  static const _swapdGrace = Duration(seconds: 5);
  static const _walletdStart = Duration(seconds: 15);
  static const _swapdStart = Duration(seconds: 15);
  static const _nativeLibChannel = MethodChannel(
    'com.fuego.fuego_wallet/native_lib_dir',
  );

  int fuegodPort;
  int walletdPort;
  final int swapdPort = 18902;

  /// Set to run another walletd than the bundled one.
  final String? walletdBinary;

  final DaemonEventBus eventBus;
  final SwapConfigService _swapConfig;
  final SupervisedProcess _walletd = SupervisedProcess(
    'fuego_walletd',
    readyLine: 'walletd holds its port',
  );
  final SupervisedProcess _swapd = SupervisedProcess('xfg-swapd');
  ChainTarget? _target;
  String? _walletdSetupError;
  String? _swapdSetupError;
  Future<void> _lastTask = Future.value();

  bool get walletdRunning => _walletd.isRunning;
  bool get swapdRunning => _swapd.isRunning;

  /// False on iOS, where an app cannot run another program.
  bool walletdInstalled = false;

  /// Starts and stops from different screens must not overlap.
  Future<T> _inTurn<T>(Future<T> Function() task) {
    final result = _lastTask.then((_) => task());
    _lastTask = result.then((_) {}, onError: (_) {});
    return result;
  }

  void _lookSoon() {
    if (_target != null) unawaited(eventBus.poll());
  }

  /// Starts walletd on [target], then xfg-swapd if it is set up. Returns why
  /// walletd does not run, or null. Once started, both are restarted whenever
  /// they end.
  Future<String?> startAll(ChainTarget target) => _inTurn(() async {
    await _stopBoth();
    _target = target;
    final error = await _startWalletd(target);
    eventBus.start(walletdPort: walletdPort, swapdPort: swapdPort);
    if (walletdInstalled) unawaited(startSwapd());
    return error;
  });

  Future<String?> _startWalletd(ChainTarget target) async {
    final binary = await _findWalletdBinary();
    walletdInstalled = binary != null;
    if (binary == null) {
      return _walletdSetupError = 'not part of this installation';
    }
    final portError = await freePortOfOldDaemon(walletdPort);
    if (portError != null) return _walletdSetupError = portError;
    final List<String> arguments;
    try {
      arguments = await _walletdArguments(target);
    } catch (error) {
      return _walletdSetupError = 'no safe place for its access token: $error';
    }
    await _walletd.start(binary, arguments);
    return _untilAnswering(_walletd, walletdPort, _walletdStart);
  }

  Future<List<String>> _walletdArguments(ChainTarget target) async => [
    '-P',
    '$walletdPort',
    if (Platform.isAndroid) ...[
      '--data-dir',
      '${(await getApplicationSupportDirectory()).path}/walletd',
    ],
    'serve',
    '--daemon-host',
    target.host,
    '--daemon-port',
    '${target.port}',
    for (final node in target.fallbackNodes) ...['--fallback-node', node],
    if (target.isLocal) '--local',
    if (target.testnet) '--testnet',
    '--await-wallet',
    '--no-swapd',
    '--stop-with-parent',
    '--auth-token-file',
    await _writeWalletdToken(),
  ];

  /// By path, never as an argument, which every local user can read.
  Future<String> _writeWalletdToken() async {
    await WalletdAuth.load();
    final path = await WalletdAuth.tokenFilePath();
    final file = File(path);
    if (!Platform.isWindows) {
      if (!file.existsSync()) await file.create();
      final chmod = await Process.run('chmod', ['600', path]);
      if (chmod.exitCode != 0) throw StateError('chmod 600 failed');
      const ownerOnly = 0x180;
      if ((await file.stat()).mode & 0x1FF != ownerOnly) {
        throw StateError('others can read $path');
      }
    }
    await file.writeAsString(WalletdAuth.token!, flush: true);
    return path;
  }

  Future<String?> _untilAnswering(
    SupervisedProcess process,
    int port,
    Duration wait,
  ) async {
    final giveUp = DateTime.now().add(wait);
    while (DateTime.now().isBefore(giveUp)) {
      if (process.failure != null) return '${process.name} ${process.failure}';
      if (process.holdsItsPort && await _answers(port)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return '${process.name} does not answer on port $port';
  }

  Future<bool> _answers(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/health'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 3),
      );
      await response.drain<void>();
      return response.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Starts xfg-swapd from the saved swap settings. Returns why it does not
  /// run, or null when it runs or is not set up for this network.
  Future<String?> startSwapd() => _inTurn(_startSwapd);

  Future<String?> _startSwapd() async {
    await _stopSwapdProcess();
    final target = _target;
    if (target == null) return _swapdSetupError = 'the wallet is not connected';
    final SwapdLaunch? launch;
    try {
      launch = await _swapConfig.swapdLaunch(
        nodeHost: target.host,
        nodePort: target.port,
        rpcPort: swapdPort,
        testnet: target.testnet,
      );
    } catch (error) {
      return _swapdSetupError = '$error';
    }
    if (launch == null) return null;
    // It takes the node's word that an escrow is mined.
    if (!target.isLocal) {
      return _swapdSetupError = 'cross-chain swaps need the built-in node';
    }
    final portError = await freePortOfOldDaemon(swapdPort, grace: _swapdGrace);
    if (portError != null) return _swapdSetupError = portError;
    await _swapd.start(
      launch.binary,
      launch.arguments,
      environment: launch.environment,
    );
    return _untilAnswering(_swapd, swapdPort, _swapdStart);
  }

  /// Stops xfg-swapd and keeps it from starting with the app until the swap
  /// settings are used to start it again.
  Future<void> turnSwapdOff() => _inTurn(() async {
    await _stopSwapdProcess();
    await _swapConfig.forgetRuntimeConfig();
    await eventBus.poll();
  });

  Future<void> _stopSwapdProcess() async {
    _swapdSetupError = null;
    await _swapd.stop(grace: _swapdGrace);
  }

  Future<void> stopAll() => _inTurn(_stopBoth);

  Future<void> _stopBoth() async {
    eventBus.stop();
    _target = null;
    _walletdSetupError = null;
    await Future.wait([
      _stopSwapdProcess(),
      _walletd.stop(
        grace: _walletdGrace,
        beforeSignal: (process) async => process.stdin.close(),
      ),
    ]);
  }

  Future<String?> _findWalletdBinary() async {
    final app = File(Platform.resolvedExecutable).parent.path;
    final nativeLibraries = Platform.isAndroid
        ? await _nativeLibChannel.invokeMethod<String>('getNativeLibraryDir')
        : null;
    final builds = '${Directory.current.path}/rust-fuego-wallet/target';
    return [
      ?walletdBinary,
      if (nativeLibraries != null) '$nativeLibraries/libfuego_walletd.so',
      '$app/${Platform.isWindows ? 'fuego_walletd.exe' : 'fuego_walletd'}',
      if (Platform.isMacOS)
        '${File(app).parent.path}/Resources/bin/fuego_walletd',
      if (kDebugMode) ...[
        '$builds/release/fuego_walletd',
        '$builds/debug/fuego_walletd',
      ],
    ].where((path) => File(path).existsSync()).firstOrNull;
  }
}
