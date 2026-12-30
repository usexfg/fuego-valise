import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/services/daemon_manager.dart';
import 'package:fuego/services/fuego_rpc_service.dart';
import 'package:fuego/services/node_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('NodeConnection platform defaults', () {
    test('platformDefaultMode is local on desktop OSes', () {
      // CI and dev machines running these tests are desktop.
      // Mobile defaults are covered by isMobile/isDesktop flags.
      if (NodeConnection.isDesktop) {
        expect(NodeConnection.platformDefaultMode(), ConnectionMode.local);
      }
      if (NodeConnection.isMobile) {
        expect(NodeConnection.platformDefaultMode(), ConnectionMode.remote);
      }
    });

    test('useLocalNode tracks mode', () {
      final dm = DaemonManager(config: NetworkConfig.mainnet);
      final rpc = FuegoRPCService(networkConfig: NetworkConfig.mainnet);
      final nc = NodeConnection(
        daemonManager: dm,
        rpcService: rpc,
        networkConfig: NetworkConfig.mainnet,
        mode: ConnectionMode.local,
      );
      expect(nc.useLocalNode, isTrue);

      final remote = NodeConnection(
        daemonManager: dm,
        rpcService: rpc,
        networkConfig: NetworkConfig.mainnet,
        mode: ConnectionMode.remote,
        remoteHost: 'node.example.org',
        remotePort: 18180,
      );
      expect(remote.useLocalNode, isFalse);
      expect(remote.remoteHost, 'node.example.org');
      expect(remote.remotePort, 18180);
    });

    test('chain calls go to walletd wherever it is installed', () {
      ConnectionEndpoints endpoints({required bool hasWalletd}) =>
          ConnectionEndpoints(
            mode: ConnectionMode.remote,
            walletPort: 18189,
            nodeHost: '207.244.247.64',
            nodePort: 18180,
            hasWalletd: hasWalletd,
          );
      final desktop = endpoints(hasWalletd: true);
      expect((desktop.chainHost, desktop.chainPort), ('127.0.0.1', 18189));
      final ios = endpoints(hasWalletd: false);
      expect((ios.chainHost, ios.chainPort), ('207.244.247.64', 18180));
    });
  });

  group('saved node', () {
    Future<NodeConnection> loadedWith(
      String host,
      int port, {
      NetworkConfig network = NetworkConfig.mainnet,
    }) async {
      SharedPreferences.setMockInitialValues({
        'node_connection_mode': 'remote',
        'node_remote_host': host,
        'node_remote_port': port,
      });
      final connection = NodeConnection(
        daemonManager: DaemonManager(config: network),
        rpcService: FuegoRPCService(networkConfig: network),
        networkConfig: network,
      );
      await connection.loadPreferences();
      return connection;
    }

    test('a node the user chose is kept', () async {
      final connection = await loadedWith('node.example.org', 19000);
      expect(connection.remoteHost, 'node.example.org');
      expect(connection.remotePort, 19000);
    });

    test('a seed that never existed gives way to the default', () async {
      final connection = await loadedWith('node1.usexfg.org', 18180);
      expect(connection.remoteHost, '207.244.247.64');
    });

    test('a mainnet seed is not used on testnet', () async {
      final connection = await loadedWith(
        '195.88.57.158',
        18180,
        network: NetworkConfig.testnet,
      );
      expect(connection.remoteHost, '207.244.247.64');
      expect(connection.remotePort, 28280);
    });

    test('only a chosen seed has the other seeds behind it', () async {
      final seed = await loadedWith('195.88.57.158', 18180);
      expect(seed.chainTarget().fallbackNodes, [
        '207.244.247.64:18180',
        '80.89.228.157:18180',
        '216.145.84.248:18180',
      ]);
      final own = await loadedWith('node.example.org', 18180);
      expect(own.chainTarget().fallbackNodes, isEmpty);
    });
  });

  test('a typed node address is checked before it is used', () {
    final connection = NodeConnection(
      daemonManager: DaemonManager(),
      rpcService: FuegoRPCService(),
      networkConfig: NetworkConfig.mainnet,
    );
    expect(connection.parseNodeAddress(' node.example.org '), (
      'node.example.org',
      18180,
    ));
    expect(connection.parseNodeAddress('10.0.0.2:28280'), ('10.0.0.2', 28280));
    for (final wrong in [
      '',
      ':18180',
      'node:port',
      'node:70000',
      'a:1:2',
      'http://node.example.org',
      '169.254.169.254:80',
    ]) {
      expect(
        () => connection.parseNodeAddress(wrong),
        throwsFormatException,
        reason: wrong,
      );
    }
  });
}
