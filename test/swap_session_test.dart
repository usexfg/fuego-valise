import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/services/daemon_event_bus.dart';
import 'package:fuego/services/daemon_manager.dart';

import 'daemon_supervisor_test.dart' show FakeService;

DaemonManager _manager({required bool isPhone, required String swapConfig}) {
  return DaemonManager(
    config: NetworkConfig.mainnet,
    service: FakeService(),
    dataDir: () async => '/data',
    swapConfig: () async => swapConfig,
    isPhone: isPhone,
    monitorInterval: const Duration(minutes: 5),
  );
}

String _label(String path, String body) {
  if (body.isEmpty) return path;
  final call = jsonDecode(body) as Map;
  return '${call['method']}';
}

/// A loopback server that records each request's method or path.
Future<(HttpServer, List<String>)> _recorder() async {
  final seen = <String>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final body = await utf8.decoder.bind(request).join();
    seen.add(_label(request.uri.path, body));
    request.response.write('{}');
    await request.response.close();
  });
  return (server, seen);
}

const _moment = Duration(milliseconds: 800);

void main() {
  test('Stop holds until the user starts swaps again', () async {
    final directory = Directory.systemTemp.createTempSync('swapd');
    addTearDown(() => directory.deleteSync(recursive: true));
    final config = File('${directory.path}/swap_config.json');
    config.writeAsStringSync('{}');
    final manager = _manager(isPhone: false, swapConfig: config.path);
    manager.swapdPort = 1;

    await manager.startAll();
    expect(manager.daemonErrors, contains('swapd'), reason: 'was launched');

    await manager.stopSwapd();
    await manager.startAll();
    expect(manager.daemonErrors, isNot(contains('swapd')));

    await manager.startSwapdOnly(configPath: config.path);
    await manager.startAll();
    expect(manager.daemonErrors, contains('swapd'));
    await manager.stopAll();
  });

  test('a phone manager never asks after xfg-swapd', () async {
    final (server, seen) = await _recorder();
    addTearDown(() => server.close(force: true));
    final manager = _manager(isPhone: true, swapConfig: '/no/config');
    manager.swapdPort = server.port;

    await manager.startAll(useLocalNode: false, daemonPort: 1);
    await Future<void>.delayed(_moment);
    await manager.stopAll();

    expect(seen, isEmpty);
  });

  for (final watch in [true, false]) {
    test('event bus with watchSwaps $watch', () async {
      final (swapd, swapdSeen) = await _recorder();
      final (walletd, walletdSeen) = await _recorder();
      addTearDown(() => swapd.close(force: true));
      addTearDown(() => walletd.close(force: true));
      final bus = DaemonEventBus(watchSwaps: watch);
      bus.start(
        fuegodPort: 1,
        walletdPort: walletd.port,
        swapdPort: swapd.port,
      );
      await Future<void>.delayed(_moment);
      bus.stop();

      expect(swapdSeen, watch ? isNotEmpty : isEmpty);
      expect(walletdSeen, watch ? contains('list_swaps') : isNotEmpty);
      if (!watch) expect(walletdSeen, isNot(contains('list_swaps')));
    });
  }
}
