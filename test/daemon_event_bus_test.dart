import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/daemon_event_bus.dart';
import 'package:fuego/services/walletd_health.dart';
import 'package:fuego/widgets/daemon_status_bar.dart';

Map<String, dynamic> _walletdSays(
  String state, {
  int height = 0,
  int target = 0,
  int peers = 0,
  String? failure,
  bool isFallback = false,
}) => {
  'status': 'ok',
  'node': {
    'state': state,
    'height': height,
    'targetHeight': target,
    'peers': peers,
    'failure': failure,
    'address': '10.0.0.1:18180',
    'isFallback': isFallback,
  },
  'wallet': null,
};

DaemonHealthSnapshot _snapshot(
  Map<String, dynamic> reply, {
  bool swapdWanted = false,
  bool swapdRunning = false,
  String? swapdError,
}) => DaemonHealthSnapshot(
  isKnown: true,
  walletd: WalletdHealth.fromJson(reply),
  swapdWanted: swapdWanted,
  swapdRunning: swapdRunning,
  swapdError: swapdError,
);

void main() {
  group('health', () {
    test('a syncing node is waiting, not broken', () {
      final health = _snapshot(
        _walletdSays('syncing', height: 500, target: 1000, peers: 4),
      );
      expect(health.allHealthy, isFalse);
      expect(health.isOnlyWaiting, isTrue);
      expect(health.displayText, 'Node is syncing: block 500 of 1000 (50.0%)');
    });

    test('an unreachable node is broken and says why', () {
      final health = _snapshot(
        _walletdSays('unreachable', failure: 'connection refused'),
      );
      expect(health.isOnlyWaiting, isFalse);
      expect(health.displayText, 'Node cannot be reached: connection refused');
    });

    test('a swap daemon that is not set up is no problem', () {
      expect(_snapshot(_walletdSays('ready')).allHealthy, isTrue);
    });

    test('a swap daemon that is set up and down is one', () {
      final health = _snapshot(
        _walletdSays('ready'),
        swapdWanted: true,
        swapdError: 'port 18902 is in use by another program',
      );
      expect(health.allHealthy, isFalse);
      expect(health.isOnlyWaiting, isFalse);
      expect(
        health.displayText,
        'Swap service: port 18902 is in use by another program',
      );
    });

    test('a backup node is named', () {
      final health = _snapshot(_walletdSays('ready', isFallback: true));
      expect(health.allHealthy, isFalse);
      expect(health.displayText, 'Connected to backup node 10.0.0.1:18180');
    });
  });

  group('polling', () {
    late HttpServer server;
    late DaemonEventBus bus;
    Object reply = _walletdSays('starting');

    setUp(() async {
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        request.response.write(reply is String ? reply : jsonEncode(reply));
        request.response.close();
      });
      bus = DaemonEventBus()..walletdPort = server.port;
    });
    tearDown(() async {
      bus.dispose();
      await server.close(force: true);
    });

    test('screens load once the node can serve the wallet', () async {
      final seen = <String?>[];
      bus.usableNode.addListener(() => seen.add(bus.usableNode.value));
      for (final state in ['starting', 'ready', 'ready', 'unreachable']) {
        reply = _walletdSays(state);
        await bus.poll();
      }
      reply = _walletdSays('ready');
      await bus.poll();
      expect(seen, ['10.0.0.1:18180', null, '10.0.0.1:18180']);
    });

    test('something else on the port is not taken for walletd', () async {
      reply = {'status': 'ok'};
      await bus.poll();
      expect(bus.health.value.walletdRunning, isFalse);
      expect(bus.health.value.walletdError, contains('not as walletd'));
      reply = '<html>';
      await bus.poll();
      expect(bus.health.value.walletdRunning, isFalse);
    });

    test(
      'a program on the port of a walletd that ended is not asked',
      () async {
        var asked = 0;
        final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => other.close(force: true));
        other.listen((request) {
          asked++;
          request.response.close();
        });
        bus
          ..walletdPort = other.port
          ..walletdFailure = (() => 'port is in use by another program');
        await bus.poll();
        expect(asked, 0);
      },
    );

    test('a walletd that ended is reported with its reason', () async {
      await server.close(force: true);
      bus.walletdFailure = () => 'stopped with code 1: no space left';
      await bus.poll();
      expect(
        bus.health.value.displayText,
        'Wallet service: stopped with code 1: no space left',
      );
      expect(bus.health.value.isOnlyWaiting, isFalse);
    });
  });

  testWidgets('the bar hides when all is well and explains when not', (
    tester,
  ) async {
    final health = ValueNotifier(const DaemonHealthSnapshot());
    addTearDown(health.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DaemonStatusBar(health: health)),
      ),
    );
    expect(find.byType(Icon), findsNothing);

    health.value = _snapshot(_walletdSays('syncing', target: 10, peers: 2));
    await tester.pump();
    expect(find.byIcon(Icons.sync), findsOneWidget);

    health.value = _snapshot(_walletdSays('unreachable', failure: 'refused'));
    await tester.pump();
    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pump();
    expect(find.text('Node: 10.0.0.1:18180'), findsOneWidget);

    health.value = _snapshot(_walletdSays('ready'));
    await tester.pump();
    expect(find.byType(Icon), findsNothing);
  });
}
