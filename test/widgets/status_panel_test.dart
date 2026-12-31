import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/screens/node/node_status.dart';
import 'package:fuego/screens/node/status_panel.dart';
import 'package:fuego/services/daemon_event_bus.dart';
import 'package:fuego/services/node_connection.dart';
import 'package:fuego/utils/theme.dart';

StatusInput _input(
  String? phase, {
  bool serviceRunning = true,
  bool isPhone = false,
  bool localNode = false,
  bool fallbackActive = false,
  bool namedNodeDown = false,
  bool nodeUnconfirmed = false,
  int? height,
  int? networkHeight,
  int? nextRetrySecs,
  String? lastError,
  bool walletLocked = false,
  bool walletOpen = true,
}) => StatusInput(
  health: phase == null
      ? null
      : WalletdHealth(
          contract: 1,
          phase: phase,
          height: height,
          networkHeight: networkHeight,
          nextRetrySecs: nextRetrySecs,
          lastError: lastError,
        ),
  serviceRunning: serviceRunning,
  isPhone: isPhone,
  localNode: localNode,
  fallbackActive: fallbackActive,
  namedNodeDown: namedNodeDown,
  nodeUnconfirmed: nodeUnconfirmed,
  walletLocked: walletLocked,
  walletOpen: walletOpen,
);

Future<void> _pump(
  WidgetTester tester,
  StatusInput Function() read, {
  Size size = const Size(360, 720),
  VoidCallback? onRetry,
  VoidCallback? onChooseAutomatic,
  VoidCallback? onReopenWallet,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.darkTheme,
      home: Scaffold(
        body: StatusPanel(
          read: read,
          onRetry: onRetry ?? () {},
          onChooseAutomatic: onChooseAutomatic ?? () {},
          onReopenWallet: onReopenWallet ?? () {},
          details: () => ['Wallet service (walletd): port 40001'],
        ),
      ),
    ),
  );
}

void main() {
  const phases = {
    'starting': 'Node: Starting.',
    'loading': 'Node: Loading the chain. This can take several minutes.',
    'syncing': 'Node: Syncing, 40 blocks left.',
    'ready': 'Node: Ready.',
    'degraded':
        'Node: Not available. The remote node is not answering. '
        'Next try in 5 s.',
    'stopping': 'Node: Stopping.',
  };

  for (final size in const [Size(360, 720), Size(1280, 800)]) {
    for (final entry in phases.entries) {
      testWidgets('${entry.key} at ${size.width.toInt()} px', (tester) async {
        final semantics = tester.ensureSemantics();
        await _pump(
          tester,
          () => _input(
            entry.key,
            height: 60,
            networkHeight: 100,
            nextRetrySecs: 5,
            lastError: 'remote node is not answering',
          ),
          size: size,
        );

        expect(find.text(entry.value), findsOneWidget);
        expect(find.bySemanticsLabel(entry.value), findsOneWidget);
        expect(
          find.textContaining('Sending works.'),
          entry.key == 'ready' ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
        semantics.dispose();
      });
    }
  }

  testWidgets('ready says what works now', (tester) async {
    await _pump(tester, () => _input('ready'));
    expect(find.text('Wallet: Sending works. Swaps are off.'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets('nothing is ready without a report or a service', (tester) async {
    for (final input in [
      _input(null),
      _input('ready', serviceRunning: false),
      _input('ready', namedNodeDown: true),
    ]) {
      final view = describeStatus(input);
      expect(view.node.level, isNot(StatusLevel.ok));
      expect(view.wallet.text, isNot(contains('Sending works')));
    }
  });

  testWidgets('sending needs an open wallet, with a late Retry', (
    tester,
  ) async {
    var reopened = 0;
    var open = false;
    await _pump(
      tester,
      () => _input('ready', walletOpen: open),
      onReopenWallet: () => reopened++,
    );
    expect(
      find.text('Wallet: The wallet is still opening. Swaps are off.'),
      findsOneWidget,
    );
    expect(find.textContaining('Sending works'), findsNothing);
    await tester.pump(const Duration(seconds: 29));
    expect(find.text('Retry'), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('Retry'));
    expect(reopened, 1);

    open = true;
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('Sending works'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets('a locked wallet is said to be locked', (tester) async {
    await _pump(tester, () => _input('ready', walletLocked: true));
    expect(
      find.text('Wallet: The wallet is locked. Swaps are off.'),
      findsOneWidget,
    );
    expect(find.textContaining('Sending works'), findsNothing);
  });

  testWidgets('a phone says swaps are view only', (tester) async {
    await _pump(tester, () => _input('ready', isPhone: true));
    expect(
      find.text('Swaps: View only. Swaps need the desktop app for now.'),
      findsOneWidget,
    );
  });

  testWidgets('a fallback is labelled and can be retried', (tester) async {
    var retries = 0;
    await _pump(
      tester,
      () => _input('ready', fallbackActive: true),
      onRetry: () => retries++,
    );
    expect(find.text(fallbackNotice), findsOneWidget);
    await tester.tap(find.text('Retry'));
    expect(retries, 1);
  });

  testWidgets('a named node that is down offers automatic', (tester) async {
    var chosen = 0;
    await _pump(
      tester,
      () => _input('degraded', namedNodeDown: true),
      onChooseAutomatic: () => chosen++,
    );
    expect(find.text(namedDownNotice), findsOneWidget);
    await tester.tap(find.text('Choose automatically'));
    expect(chosen, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unconfirmed automatic choice is labelled', (tester) async {
    await _pump(tester, () => _input('ready', nodeUnconfirmed: true));
    expect(find.text(unconfirmedNotice), findsOneWidget);
  });

  testWidgets('raw errors and ports appear only in Details', (tester) async {
    await _pump(
      tester,
      () => _input('degraded', localNode: true, lastError: 'exit status 134'),
    );
    expect(find.textContaining('134'), findsNothing);
    expect(find.textContaining('40001'), findsNothing);
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.textContaining('40001'), findsOneWidget);
  });

  testWidgets('the panel follows a changed report', (tester) async {
    var phase = 'loading';
    await _pump(tester, () => _input(phase));
    phase = 'ready';
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Node: Ready.'), findsOneWidget);
  });

  testWidgets('the page keeps its state when the panel hides', (tester) async {
    var phase = 'loading';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatusPanel(
            read: () => _input(phase),
            onRetry: () {},
            onChooseAutomatic: () {},
            onReopenWallet: () {},
            details: () => const [],
            alwaysShow: false,
            child: const TextField(),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'kept');
    phase = 'ready';
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('Node:'), findsNothing);
    expect(find.text('kept'), findsOneWidget);
  });

  test('the splash shows no warning for a slow node', () {
    const slow = ConnectionEndpoints(
      mode: ConnectionMode.local,
      walletHost: '127.0.0.1',
      walletPort: 1,
      chainHost: '127.0.0.1',
      chainPort: 2,
      proxyRunning: true,
    );
    expect(splashWarning(slow, failed: false), isNull);
    expect(splashWarning(null, failed: false), isNull);
    expect(splashWarning(null, failed: true), isNotNull);
  });

  test('the health report gives blocks left and the next retry', () {
    final report = WalletdHealth.parse(
      '{"contract":1,"phase":"syncing","node":'
      '{"height":7,"network_height":10,"next_retry_secs":4}}',
    )!;
    expect(report.blocksLeft, 3);
    expect(report.nextRetrySecs, 4);
  });
}
