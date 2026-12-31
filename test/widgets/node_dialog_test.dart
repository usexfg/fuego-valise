import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/screens/node/node_dialog.dart';
import 'package:fuego/screens/node/own_node_question.dart';
import 'package:fuego/services/node_connection.dart';
import 'package:fuego/utils/theme.dart';

class FakeNodes extends Fake implements NodeConnection {
  @override
  final bool isPhone;
  @override
  NodeChoice choice;
  @override
  bool needsNodeQuestion = true;
  final List<NodeChoice> set = [];

  FakeNodes({
    required this.isPhone,
    this.choice = const NodeChoice.automatic(),
  });

  @override
  NetworkConfig get networkConfig => NetworkConfig.mainnet;

  @override
  bool get fallbackActive => false;

  @override
  Future<void> markNodeQuestionAnswered() async => needsNodeQuestion = false;

  @override
  Future<List<NodeCandidate>> candidates() async => const [
    NodeCandidate(
      host: 'one.example.com',
      port: 18180,
      reachable: true,
      height: 1234,
      responseTime: Duration(milliseconds: 45),
    ),
    NodeCandidate(host: 'two.example.com', port: 18180),
  ];

  @override
  Future<ConnectionEndpoints> setNodeChoice(
    NodeChoice choice, {
    bool useTestnet = false,
  }) async {
    set.add(choice);
    this.choice = choice;
    needsNodeQuestion = false;
    return const ConnectionEndpoints(
      mode: ConnectionMode.remote,
      walletHost: '127.0.0.1',
      walletPort: 1,
      chainHost: 'one.example.com',
      chainPort: 18180,
      proxyRunning: true,
    );
  }
}

const _phone = Size(360, 720);
const _desktop = Size(1280, 800);

Future<BuildContext> _host(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  late BuildContext context;
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.darkTheme,
      home: Builder(
        builder: (c) {
          context = c;
          return const Scaffold();
        },
      ),
    ),
  );
  return context;
}

Future<void> _ask(
  WidgetTester tester,
  BuildContext context,
  FakeNodes nodes,
) async {
  askNodeQuestionIfNeeded(context, nodes, useTestnet: false);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('phone: automatic is ticked and disables the list', (
    tester,
  ) async {
    final nodes = FakeNodes(isPhone: true);
    await _ask(tester, await _host(tester, _phone), nodes);

    expect(find.text('Run my own node'), findsNothing);
    expect(find.text(nodePrivacyLine), findsOneWidget);
    expect(find.text('Reachable · height 1234 · 45 ms'), findsOneWidget);
    expect(find.text('Not reachable'), findsOneWidget);
    expect(
      tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      isTrue,
    );
    for (final tile in tester.widgetList<ListTile>(
      find.ancestor(
        of: find.textContaining('.example.com:18180'),
        matching: find.byType(ListTile),
      ),
    )) {
      expect(tile.enabled, isFalse);
    }
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone: cancel keeps automatic and counts as answered', (
    tester,
  ) async {
    final nodes = FakeNodes(isPhone: true);
    final context = await _host(tester, _phone);
    await _ask(tester, context, nodes);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(nodes.set, isEmpty);
    expect(nodes.choice, const NodeChoice.automatic());
    expect(nodes.needsNodeQuestion, isFalse);
    await _ask(tester, context, nodes);
    expect(find.byType(NodeDialog), findsNothing);
  });

  testWidgets('phone: the back button counts as cancel', (tester) async {
    final nodes = FakeNodes(isPhone: true);
    await _ask(tester, await _host(tester, _phone), nodes);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(NodeDialog), findsNothing);
    expect(nodes.needsNodeQuestion, isFalse);
  });

  testWidgets('the question is shown once, not stacked', (tester) async {
    final nodes = FakeNodes(isPhone: true);
    final context = await _host(tester, _phone);
    askNodeQuestionIfNeeded(context, nodes, useTestnet: false);
    askNodeQuestionIfNeeded(context, nodes, useTestnet: false);
    await tester.pumpAndSettle();
    expect(find.byType(NodeDialog), findsOneWidget);
  });

  testWidgets('a dialog removed by the lock screen is asked again', (
    tester,
  ) async {
    final nodes = FakeNodes(isPhone: true);
    final context = await _host(tester, _phone);
    await _ask(tester, context, nodes);
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(builder: (_) => const Scaffold()),
      (_) => false,
    );
    await tester.pumpAndSettle();
    expect(nodes.needsNodeQuestion, isTrue);

    final next = tester.element(find.byType(Scaffold));
    await _ask(tester, next, nodes);
    expect(find.byType(NodeDialog), findsOneWidget);
  });

  testWidgets('a typed address is checked and saved', (tester) async {
    final nodes = FakeNodes(isPhone: true);
    await _ask(tester, await _host(tester, _phone), nodes);
    await tester.tap(find.text('Choose automatically'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'bad address/');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text(nodeAddressError), findsOneWidget);
    expect(nodes.set, isEmpty);
    expect(tester.takeException(), isNull);

    await tester.enterText(find.byType(TextField), 'my.example.com:1234');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(nodes.set, [const NodeChoice.named('my.example.com', 1234)]);
  });

  testWidgets('a node can be picked from the list', (tester) async {
    final nodes = FakeNodes(isPhone: true);
    await _ask(tester, await _host(tester, _phone), nodes);
    await tester.tap(find.text('Choose automatically'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('one.example.com:18180'));
    await tester.tap(find.text('one.example.com:18180'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(nodes.set, [const NodeChoice.named('one.example.com', 18180)]);
  });

  testWidgets('desktop dialog can run its own node', (tester) async {
    final nodes = FakeNodes(isPhone: false);
    final context = await _host(tester, _desktop);
    showNodeDialog(context, nodes, useTestnet: false);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run my own node'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(nodes.set, [const NodeChoice.ownNode()]);
    expect(tester.takeException(), isNull);
  });

  for (final size in const [_phone, _desktop]) {
    testWidgets('desktop question fits ${size.width.toInt()} px', (
      tester,
    ) async {
      final nodes = FakeNodes(isPhone: false);
      final context = await _host(tester, size);
      await _ask(tester, context, nodes);
      expect(find.text('Run your own node on this computer?'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Keep using a remote node'));
      await tester.pumpAndSettle();
      expect(nodes.set, isEmpty);
      expect(nodes.needsNodeQuestion, isFalse);
      await _ask(tester, context, nodes);
      expect(find.byType(OwnNodeQuestion), findsNothing);
    });
  }

  testWidgets('a tap outside does not answer the desktop question', (
    tester,
  ) async {
    final nodes = FakeNodes(isPhone: false);
    await _ask(tester, await _host(tester, _desktop), nodes);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(OwnNodeQuestion), findsOneWidget);
    expect(nodes.needsNodeQuestion, isTrue);
  });

  testWidgets('desktop question: run my own node', (tester) async {
    final nodes = FakeNodes(isPhone: false);
    await _ask(tester, await _host(tester, _desktop), nodes);
    await tester.tap(find.text('Run my own node'));
    await tester.pumpAndSettle();
    expect(nodes.set, [const NodeChoice.ownNode()]);
  });
}
