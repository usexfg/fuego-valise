import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/core/daemon_client.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/services/daemon_manager.dart';
import 'package:fuego/services/fuego_daemon_client.dart' as hearth;
import 'package:fuego/services/fuego_rpc_service.dart';
import 'package:fuego/services/fuego_vault_service.dart';
import 'package:fuego/services/node_connection.dart';
import 'package:fuego/services/port_holder.dart';
import 'package:fuego/services/swap_config_service.dart';
import 'package:fuego/services/walletd_health.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The app's own connection, wallet and swap classes against the real daemons
/// on testnet ports. Needs a directory with fuego_walletd, fuegod and xfg-swapd
/// in FUEGO_LIVE_BUNDLE, XDG_DATA_HOME set to an empty directory, and
/// libfuego_ffi on the library path; see AGENTS.md.
void main() {
  final bundle = Platform.environment['FUEGO_LIVE_BUNDLE'];
  final skip = bundle == null ? 'FUEGO_LIVE_BUNDLE is not set' : false;
  const config = NetworkConfig.testnet;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late Directory appData;
  late DaemonManager daemons;
  late NodeConnection connection;
  late SwapConfigService swaps;
  final opened = <WalletCubit>[];

  Future<void> until(
    String what,
    FutureOr<bool> Function() check, {
    int seconds = 30,
  }) async {
    final giveUp = DateTime.now().add(Duration(seconds: seconds));
    while (!await check()) {
      if (DateTime.now().isAfter(giveUp)) {
        fail('$what: ${daemons.eventBus.health.value.displayText}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<List<int>> pidsOf(String program) async {
    final found = await Process.run('pgrep', ['-f', '$bundle/$program']);
    return '${found.stdout}'
        .split('\n')
        .map(int.tryParse)
        .whereType<int>()
        .toList();
  }

  NodeState? nodeState() => daemons.eventBus.health.value.node?.state;

  setUp(() async {
    HttpOverrides.global = null;
    appData = await Directory.systemTemp.createTemp('fuego_live');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => appData.path,
    );
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    swaps = SwapConfigService(swapdPath: '$bundle/xfg-swapd');
    daemons = DaemonManager(
      config: config,
      swapConfig: swaps,
      walletdBinary: '$bundle/fuego_walletd',
    );
    connection = NodeConnection(
      daemonManager: daemons,
      rpcService: FuegoRPCService(
        host: '127.0.0.1',
        port: config.walletRpcPort,
        networkConfig: config,
      ),
      networkConfig: config,
      mode: ConnectionMode.local,
    );
  });

  tearDown(() async {
    for (final cubit in opened) {
      await cubit.close();
    }
    opened.clear();
    await connection.disconnect();
    await appData.delete(recursive: true);
  });

  test(
    'the wallet syncs, survives a crash of each daemon, and stops cleanly',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      final endpoints = await connection.connect();
      expect(endpoints.error, isNull);
      await until('node ready', () => nodeState() == NodeState.ready);

      final chain = FuegoDaemonClient(
        host: endpoints.chainHost,
        port: endpoints.chainPort,
        walletPort: endpoints.walletPort,
      );
      final hearthClient = hearth.FuegoDaemonClient(
        networkConfig: config,
        walletPort: endpoints.walletPort,
      )..updateNode(endpoints.chainHost, port: endpoints.chainPort);
      expect(await chain.getBlockTimestamp(0).catchError((_) => 1), isPositive);
      expect(await hearthClient.getNetworkHeight(), isPositive);
      await hearthClient.getHeatMetrics();

      final vault = FuegoVaultService()..setTestnet(true);
      await vault.init();
      await vault.createNew(password: 'live-test-password');
      final cubit = WalletCubit(
        chain,
        rpcService: connection.rpcService,
        vault: vault,
      );
      opened.add(cubit);
      await cubit.onUnlocked();
      expect(cubit.state.address, vault.cachedAddress);
      expect(daemons.eventBus.health.value.walletdRunning, isTrue);

      await chain.startMining(address: vault.cachedAddress);
      await until(
        'mined coins reach the wallet',
        () => cubit.state.balance > 0 && cubit.state.scannedHeight > 3,
        seconds: 60,
      );
      await chain.stopMining();
      final mined = cubit.state.balance;

      final fuegod = (await pidsOf('fuegod')).single;
      Process.killPid(fuegod, ProcessSignal.sigkill);
      await until('fuegod runs again', () async {
        final running = await pidsOf('fuegod');
        return running.isNotEmpty && !running.contains(fuegod);
      });
      await until(
        'node is back',
        () async =>
            nodeState() == NodeState.ready &&
            await hearthClient
                .getNetworkHeight()
                .then((_) => true)
                .catchError((_) => false),
      );

      final walletd = (await pidsOf('fuego_walletd')).single;
      Process.killPid(walletd, ProcessSignal.sigkill);
      await until(
        'walletd loss is noticed',
        () => !daemons.eventBus.health.value.walletdRunning,
      );
      await until(
        'the vault is open in the new walletd',
        () =>
            daemons.eventBus.health.value.walletd?.wallet?.height != null &&
            cubit.state.isConnected,
        seconds: 40,
      );
      await cubit.refreshWallet();
      expect(cubit.state.balance, greaterThanOrEqualTo(mined));

      vault.lock();
      await until(
        'locking closes the wallet in walletd',
        () => daemons.eventBus.health.value.walletd?.wallet == null,
      );

      await connection.disconnect();
      expect(await pidsOf('fuegod'), isEmpty);
      expect(await pidsOf('fuego_walletd'), isEmpty);
    },
  );

  test(
    'xfg-swapd starts from saved settings, restarts, and stays off once stopped',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await connection.connect();
      expect(daemons.eventBus.health.value.swapdWanted, isFalse);
      await swaps.generateConfig(
        network: 'testnet',
        chains: {
          'eth': SwapChainConfig(
            wif: '11' * 32,
            rpcUrl: 'http://127.0.0.1:8545',
            chainId: 11155111,
            htlcRegistry: '0x${'11' * 20}',
          ),
        },
      );
      await swaps.saveRuntimeConfig();
      expect(await daemons.startSwapd(), isNull);
      await until('swapd ready', () => daemons.eventBus.swapdReady.value);

      final first = (await pidsOf('xfg-swapd')).single;
      Process.killPid(first, ProcessSignal.sigkill);
      await until(
        'swapd restarted',
        () async =>
            daemons.eventBus.swapdReady.value &&
            !(await pidsOf('xfg-swapd')).contains(first),
      );

      await connection.connect();
      await until('swapd after a reconnect', () => daemons.swapdRunning);
      await daemons.turnSwapdOff();
      expect(await pidsOf('xfg-swapd'), isEmpty);
      await connection.connect();
      expect(daemons.swapdRunning, isFalse);
    },
  );

  test(
    'a walletd left by a crashed app is ended and replaced',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final leftover = await Process.start('$bundle/fuego_walletd', [
        '-P',
        '${config.walletRpcPort}',
        'serve',
        '--daemon-host',
        '127.0.0.1',
        '--daemon-port',
        '1',
        '--await-wallet',
        '--no-swapd',
      ]);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect((await connection.connect()).error, isNull);
      await leftover.exitCode.timeout(const Duration(seconds: 1));
      await until('node ready', () => nodeState() == NodeState.ready);
    },
  );

  test(
    'when the chosen node stops, the app moves to the next one and back',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final vault = FuegoVaultService()..setTestnet(true);
      await vault.init();
      await vault.createNew(password: 'live-test-password');
      // A backup whose last block is hours old is not accepted, and the genesis
      // block is.
      Future<void> mineRecentBlock(int port) async {
        final dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:$port'));
        addTearDown(dio.close);
        await until('node $port has a recent block', () async {
          try {
            await dio.post<dynamic>(
              '/start_mining',
              data: {'miner_address': vault.cachedAddress, 'threads_count': 1},
            );
            final info = await dio.get<Map<String, dynamic>>('/getinfo');
            return (info.data!['height'] as int) > 1;
          } on DioException {
            return false;
          }
        });
      }

      const chosenPort = 28381;
      const backupPort = 28382;
      Future<Process> node(int port, int p2pPort) async {
        final data = await Directory('${appData.path}/node$port').create();
        final process = await Process.start('$bundle/fuegod', [
          '--testnet',
          '--data-dir',
          data.path,
          '--rpc-bind-port',
          '$port',
          '--p2p-bind-port',
          '$p2pPort',
          '--no-console',
        ]);
        unawaited(process.stdout.drain<void>());
        unawaited(process.stderr.drain<void>());
        return process;
      }

      final backup = await node(backupPort, 20882);
      addTearDown(backup.kill);
      final chosen = await node(chosenPort, 20881);
      await Future.wait([
        mineRecentBlock(chosenPort),
        mineRecentBlock(backupPort),
      ]);

      await File(
        '${appData.path}/swap_config.runtime.json',
      ).writeAsString('{"network": "testnet"}');
      await daemons.startAll(
        const ChainTarget.remote(
          host: '127.0.0.1',
          port: chosenPort,
          testnet: true,
          fallbackNodes: ['127.0.0.1:$backupPort'],
        ),
      );
      final usable = daemons.eventBus.usableNode;
      await until('chosen node', () => usable.value?.endsWith('81') ?? false);
      await until(
        'swaps are refused on a remote node',
        () =>
            daemons.eventBus.health.value.swapdError?.contains(
              'need the built-in node',
            ) ??
            false,
      );
      expect(await pidsOf('xfg-swapd'), isEmpty);
      chosen.kill(ProcessSignal.sigkill);
      await until('backup node', () => usable.value?.endsWith('82') ?? false);
      expect(
        daemons.eventBus.health.value.displayText,
        startsWith('Connected to backup node 127.0.0.1:$backupPort'),
      );
      addTearDown((await node(chosenPort, 20881)).kill);
      await until(
        'chosen node again',
        () => usable.value?.endsWith('81') ?? false,
        seconds: 90,
      );
    },
  );

  test('a port held by another program is reported', skip: skip, () async {
    final other = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      config.walletRpcPort,
    );
    addTearDown(other.close);
    expect(
      await freePortOfOldDaemon(config.walletRpcPort),
      contains('another program'),
    );
    expect((await connection.connect()).error, contains('another program'));
  });
}
