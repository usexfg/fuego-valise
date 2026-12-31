import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/services/daemon_manager.dart';
import 'package:fuego/services/fuego_rpc_service.dart';
import 'package:fuego/services/node_connection.dart';
import 'package:fuego/services/walletd_auth.dart';
import 'package:fuego/services/walletd_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeService implements WalletdService {
  final List<String> calls = [];
  final List<Map<String, Object?>> configs = [];
  final List<Duration> stopWaits = [];
  Completer<void>? startGate;
  int failStarts = 0;
  bool running = false;
  bool listening = false;
  int port = 40000;
  String phase = 'ready';
  int restarts = 0;
  int consecutiveFailures = 0;

  Map<String, dynamic> get _bound => {
    'ok': true,
    'port': port,
    'token': 'token-$port',
  };

  @override
  Future<Map<String, dynamic>> start(Map<String, Object?> config) async {
    calls.add('start');
    configs.add(config);
    await startGate?.future;
    if (running) return {'ok': false, 'error': 'already running'};
    if (failStarts > 0) {
      failStarts--;
      return {'ok': false, 'error': 'boom'};
    }
    running = listening = true;
    port++;
    return _bound;
  }

  @override
  Future<Map<String, dynamic>> status() async => {
    'contract': 1,
    'phase': phase,
    'listening': listening,
    'node': {
      'rpc_port': 18180,
      'restarts': restarts,
      'consecutive_failures': consecutiveFailures,
    },
  };

  @override
  Future<Map<String, dynamic>> relisten() async {
    calls.add('relisten');
    if (!running) return {'ok': false, 'error': 'not running'};
    listening = true;
    port++;
    return _bound;
  }

  @override
  Future<Map<String, dynamic>> stop(Duration wait) async {
    calls.add('stop');
    stopWaits.add(wait);
    running = listening = false;
    return {'ok': true, 'node_stopped': true};
  }
}

const _net = NetworkConfig(
  type: NetworkType.mainnet,
  name: 'test',
  addressPrefix: 'fire',
  networkId: 'fuego-mainnet',
  daemonRpcPort: 18180,
  walletRpcPort: 18189,
  seedNodes: ['seed-a:18180', 'seed-b:18180'],
);

DaemonManager _manager(
  FakeService service, {
  bool isPhone = false,
  Duration monitorInterval = const Duration(milliseconds: 20),
}) =>
    DaemonManager(
      config: _net,
      service: service,
      dataDir: () async => '/data',
      swapConfig: () async => '/no/swap_config.json',
      isPhone: isPhone,
      restartDelays: const [Duration(milliseconds: 10)],
      monitorInterval: monitorInterval,
    )..swapdPort = 1;

NodeCandidate _node(
  String host, {
  int height = 100,
  int ms = 10,
  bool reachable = true,
  String network = 'mainnet',
}) => NodeCandidate(
  host: host,
  port: 18180,
  reachable: reachable,
  height: height,
  network: network,
  responseTime: Duration(milliseconds: ms),
);

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 500 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(condition(), isTrue);
}

void main() {
  late FakeService service;
  late DaemonManager manager;
  final reachable = <String, bool>{};

  NodeConnection connection({bool isPhone = false, String? host}) {
    manager = _manager(service, isPhone: isPhone);
    return NodeConnection(
      daemonManager: manager,
      rpcService: FuegoRPCService(networkConfig: _net),
      networkConfig: _net,
      mode: host == null ? null : ConnectionMode.remote,
      remoteHost: host,
      nodeCheckInterval: const Duration(milliseconds: 10),
      probe: (h, p) async => _node(
        h,
        ms: h == 'seed-a' ? 5 : 50,
        reachable: reachable[h] ?? true,
      ),
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    service = FakeService();
    manager = _manager(service);
    reachable.clear();
  });

  tearDown(() => manager.stopAll());

  group('wallet service', () {
    test('starts with the node config and keeps the token in memory', () async {
      expect(await manager.startAll(startSwapd: false), isNull);
      final config = service.configs.single;
      expect(config['mode'], 'local');
      expect(config['data_dir'], '/data');
      expect(config['fuegod_path'], isNotNull);
      expect(manager.walletdPort, service.port);
      expect(WalletdAuth.token, 'token-${service.port}');
      await manager.stopAll();
      expect(WalletdAuth.token, isNull);
    });

    test('a phone never starts a node', () async {
      manager = _manager(service, isPhone: true);
      await manager.startAll(daemonHost: 'seed-a', startSwapd: false);
      expect(service.configs.single['mode'], 'remote');
      expect(service.configs.single.containsKey('fuegod_path'), isFalse);
    });

    test('a failing start is retried until it works', () async {
      service.failStarts = 3;
      expect(await manager.startAll(startSwapd: false), 'boom');
      await _until(() => manager.walletdRunning);
      expect(service.configs, hasLength(4));
    });

    test('a lost listener is rebound and the new port published', () async {
      var replacements = 0;
      manager.onDaemonsChanged = ({required bool replaced}) {
        if (replaced) replacements++;
      };
      await manager.startAll(startSwapd: false);
      final first = manager.walletdPort;
      service.listening = false;
      await _until(() => manager.walletdPort > first);
      await _until(() => manager.walletdRunning);
      expect(WalletdAuth.token, 'token-${manager.walletdPort}');
      expect(service.calls.where((c) => c == 'relisten'), hasLength(1));
      await _until(() => replacements == 1);
    });

    test('a stop during a start leaves nothing running', () async {
      service.startGate = Completer<void>();
      final start = manager.startAll(startSwapd: false);
      await _until(() => service.calls.contains('start'));
      final stop = manager.stopAll();
      service.startGate!.complete();
      await Future.wait([start, stop]);
      expect(service.running, isFalse);
      expect(manager.walletdRunning, isFalse);
    });

    test('a second start during a start replaces it', () async {
      service.startGate = Completer<void>();
      final first = manager.startAll(startSwapd: false);
      await _until(() => service.calls.contains('start'));
      final second = manager.startAll(startSwapd: false);
      service.startGate!.complete();
      expect(await second, isNull);
      await first;
      expect(service.calls, ['start', 'stop', 'start']);
      expect(manager.walletdRunning, isTrue);
    });

    test('app exit waits only the short time', () async {
      await manager.startAll(startSwapd: false);
      await manager.stopAll(appExiting: true);
      expect(service.stopWaits.single, manager.exitTimeout);
      expect(manager.exitTimeout, lessThan(const Duration(seconds: 5)));
    });

    test('closing the app calls stop once, with the short wait', () async {
      final nodes = connection();
      await nodes.connect();
      await nodes.disconnect(appExiting: true);
      await nodes.disconnect(appExiting: true);
      expect(service.stopWaits, [manager.exitTimeout]);
    });

    test('resume rebinds a listener the system closed', () async {
      manager = _manager(service, monitorInterval: const Duration(hours: 1));
      await manager.startAll(startSwapd: false);
      await manager.resume();
      expect(service.calls, ['start']);
      service.listening = false;
      await manager.resume();
      expect(service.calls, ['start', 'relisten']);
      expect(manager.walletdRunning, isTrue);
      expect(manager.walletdPort, service.port);
    });

    test('overlapping connect calls start the service once', () async {
      final nodes = connection();
      final results = await Future.wait([
        nodes.connect(),
        nodes.connect(),
        nodes.connect(),
      ]);
      expect(service.calls, ['start']);
      expect(results[0], same(results[2]));
      expect(results[1], same(results[2]));
      await nodes.disconnect();
    });
  });

  group('NodeChoice', () {
    ({NodeCandidate node, bool confirmed})? pick(List<NodeCandidate> nodes) =>
        NodeConnection.pickAutomatic(nodes, network: 'mainnet');

    test('automatic takes the fastest node near the median height', () {
      String? host(List<NodeCandidate> nodes) => pick(nodes)?.node.host;
      expect(host([_node('slow', ms: 90), _node('fast', ms: 5)]), 'fast');
      final two = [_node('a'), _node('b', ms: 50)];
      expect(host([...two, _node('six', height: 94, ms: 1)]), 'a');
      expect(host([...two, _node('five', height: 95, ms: 1)]), 'five');
      expect(host([_node('ok'), _node('t', network: 'testnet', ms: 1)]), 'ok');
      expect(pick([_node('down', reachable: false)]), isNull);
    });

    test('one false height among three does not exclude the others', () {
      for (final lie in [999999, 0]) {
        final choice = pick([
          _node('honest', ms: 20),
          _node('other', ms: 30),
          _node('liar', height: lie, ms: 1),
        ])!;
        expect(choice.node.host, 'honest');
        expect(choice.confirmed, isTrue);
      }
    });

    test('one false height among five does not exclude the others', () {
      for (final lie in [999999, 0]) {
        final choice = pick([
          _node('liar', height: lie, ms: 1),
          _node('a', height: 99, ms: 40),
          _node('b', height: 100, ms: 20),
          _node('c', height: 101, ms: 30),
          _node('d', height: 102, ms: 50),
        ])!;
        expect(choice.node.host, 'b');
      }
    });

    test('one or two answers are accepted but unconfirmed', () {
      expect(pick([_node('a')])!.confirmed, isFalse);
      final choice = pick([_node('a'), _node('b', height: 9999, ms: 1)])!;
      expect(choice.node.host, 'b');
      expect(choice.confirmed, isFalse);
    });

    test('typed addresses are checked', () {
      NodeChoice? parse(String s) =>
          NodeConnection.parseNodeAddress(s, port: 18180);
      expect(parse('my.node:1234'), const NodeChoice.named('my.node', 1234));
      expect(parse('my.node'), const NodeChoice.named('my.node', 18180));
      expect(parse('169.254.169.254'), isNull);
      expect(parse('a/b'), isNull);
      expect(parse('host:70000'), isNull);
    });

    test('desktop defaults to its own node, phones to automatic', () {
      expect(connection().choice, const NodeChoice.ownNode());
      expect(connection(isPhone: true).choice, const NodeChoice.automatic());
    });

    test('a phone cannot run its own node', () async {
      final nodes = connection(isPhone: true);
      final ep = await nodes.setNodeChoice(const NodeChoice.ownNode());
      expect(ep.error, isNotNull);
      expect(nodes.choice, const NodeChoice.automatic());
    });

    test('a desktop saved as remote is asked once', () async {
      SharedPreferences.setMockInitialValues({
        'node_connection_mode': 'remote',
      });
      final nodes = connection();
      await nodes.loadPreferences();
      expect(nodes.needsNodeQuestion, isTrue);
      await nodes.markNodeQuestionAnswered();
      await nodes.loadPreferences();
      expect(nodes.needsNodeQuestion, isFalse);
    });

    test('a new desktop is not asked, a new phone is', () async {
      final desktop = connection();
      await desktop.loadPreferences();
      expect(desktop.needsNodeQuestion, isFalse);
      final phone = connection(isPhone: true);
      await phone.loadPreferences();
      expect(phone.needsNodeQuestion, isTrue);
    });

    test('a fallback lasts one session and is not saved', () async {
      service
        ..phase = 'degraded'
        ..consecutiveFailures = 3;
      final nodes = connection();
      await nodes.connect();
      await _until(() => nodes.lastEndpoints?.fallbackActive ?? false);
      expect(nodes.mode, ConnectionMode.local);
      expect(service.configs.last['mode'], 'remote');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), isEmpty);
      await nodes.disconnect();
    });

    test('a lifetime restart count does not cause a fallback', () async {
      service
        ..phase = 'degraded'
        ..restarts = 50
        ..consecutiveFailures = 2;
      final nodes = connection();
      await nodes.connect();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(nodes.fallbackActive, isFalse);
      await nodes.disconnect();
    });

    test('a named node that stops answering is reported, not replaced', () async {
      final nodes = connection(host: 'mine');
      await nodes.connect();
      reachable['mine'] = false;
      await _until(() => nodes.lastEndpoints!.namedNodeDown);
      expect(nodes.lastEndpoints!.chainHost, 'mine');
      expect(service.configs, hasLength(1));
      await nodes.disconnect();
    });

    test('automatic moves on when its node stops answering', () async {
      final nodes = connection(isPhone: true);
      await nodes.connect();
      expect(nodes.lastEndpoints!.chainHost, 'seed-a');
      expect(nodes.lastEndpoints!.nodeUnconfirmed, isTrue);
      reachable['seed-a'] = false;
      await _until(() => nodes.lastEndpoints!.chainHost == 'seed-b');
      await nodes.disconnect();
    });
  });

  test('fuegod and xfg-swapd take .exe on Windows only', () {
    for (final os in ['linux', 'macos', 'windows']) {
      for (final name in ['fuegod', 'xfg-swapd']) {
        final paths = DaemonManager.binaryCandidates(
          name,
          os: os,
          executableDir: '/app',
          bundleDir: '/bundle',
          workingDir: '/src',
        );
        final file = os == 'windows' ? '$name.exe' : name;
        expect(paths.first, '/app/$file');
        expect(paths.every((path) => path.endsWith('/$file')), isTrue);
      }
    }
  });

  test('the data directory is the one walletd used', () {
    String? dir(String os, Map<String, String> env) =>
        DaemonManager.desktopDataDir(os, env);
    expect(dir('linux', {'HOME': '/h'}), '/h/.local/share/fuego-wallet');
    expect(
      dir('linux', {'HOME': '/h', 'XDG_DATA_HOME': '/x'}),
      '/x/fuego-wallet',
    );
    expect(
      dir('macos', {'HOME': '/h'}),
      '/h/Library/Application Support/org.usexfg.fuego-wallet',
    );
    expect(
      dir('windows', {'LOCALAPPDATA': r'C:\L'}),
      r'C:\L\usexfg\fuego-wallet\data',
    );
    expect(dir('android', {}), isNull);
  });
}
