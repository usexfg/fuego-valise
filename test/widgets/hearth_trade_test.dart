import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/hearth/hearth_cubit.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/models/hearth_estimate.dart';
import 'package:fuego/models/hearth_orders.dart';
import 'package:fuego/models/heat_amm.dart';
import 'package:fuego/screens/fuego/hearth/hearth_screen.dart';
import 'package:fuego/services/fuego_daemon_client.dart';
import 'package:fuego/utils/hearth_amount.dart';

import 'fixed_wallet_cubit.dart';

class _Daemon extends FuegoDaemonClient {
  int? height = 1111111;
  DateTime quoteTime = DateTime.now();
  Completer<void> quoteGate = Completer<void>()..complete();
  Completer<void> swapGate = Completer<void>()..complete();
  final swaps = <(bool, int, int)>[];
  List<UnminedTransaction> unmined = const [];
  final released = <String>[];
  HearthEstimate shares = const HearthEstimate(
    amount: 28284271,
    otherNodes: 2,
    singleNode: false,
  );
  final consents = <bool>[];
  final withdrawals = <(int, int, int, bool)>[];
  final deposits = <(int, int, int, bool)>[];

  @override
  Future<HearthEstimate> estimateRemoveLiquidity(int shares) async =>
      this.shares;

  @override
  Future<Map<String, dynamic>> removeLiquidity({
    required int shares,
    required int minXfg,
    required int minHeat,
    required bool acceptSingleNode,
  }) async {
    withdrawals.add((shares, minXfg, minHeat, acceptSingleNode));
    return {'txHash': 'out123'};
  }

  @override
  Future<HearthEstimate> estimateAddLiquidity({
    required int xfgAmount,
    required int heatAmount,
  }) async => shares;

  @override
  Future<Map<String, dynamic>> addLiquidity({
    required int xfgAmount,
    required int heatAmount,
    required HearthEstimate confirmed,
  }) async {
    deposits.add((
      xfgAmount,
      heatAmount,
      confirmed.amount,
      confirmed.singleNode,
    ));
    return {'txHash': 'lp123'};
  }

  @override
  Future<PoolInfo> getPoolInfo() async => PoolInfo.fromJson(const {
    'reserve_xfg': 80000000000,
    'reserve_heat': 10000000000,
    'spot_price': 1250000,
    'total_lp_shares': 28284271247,
  });

  @override
  Future<double?> getHeatUsd() async => null;

  @override
  Future<int> getNetworkHeight() async =>
      height ?? (throw DaemonException('down'));

  @override
  Future<OrderBookState> getOrderbookState() async => orderBookFromReply(const {
    'orders': [
      {'side': 1, 'amount': 20000000, 'target_price': 1300000},
      {'side': 1, 'amount': 10000000, 'target_price': 1300000},
      {'side': 0, 'amount': 1200000, 'target_price': 1200000},
    ],
  });

  @override
  Future<List<MyLimitOrder>> getMyLimitOrders() async => const [];

  @override
  Future<List<UnminedTransaction>> getUnminedTransactions() async => unmined;

  @override
  Future<Map<String, dynamic>> releaseTransaction(String txHash) async {
    released.add(txHash);
    return {'txHash': txHash};
  }

  @override
  Future<HearthQuote> getAmmQuote({
    required bool sellXfg,
    required int amount,
  }) async {
    await quoteGate.future;
    return HearthQuote(
      sellXfg: sellXfg,
      input: amount,
      checked: HearthEstimate(
        amount: 12359550,
        otherNodes: shares.otherNodes,
        singleNode: shares.singleNode,
      ),
      fee: 1,
      priceImpactBps: 1,
      fetchedAt: quoteTime,
    );
  }

  @override
  Future<Map<String, dynamic>> swap({
    required bool sellXfg,
    required int inputAmount,
    required int minOutput,
    required bool acceptSingleNode,
  }) async {
    consents.add(acceptSingleNode);
    swaps.add((sellXfg, inputAmount, minOutput));
    await swapGate.future;
    return {'txHash': 'abc123'};
  }
}

Future<HearthCubit> _show(
  WidgetTester tester,
  _Daemon daemon, [
  WalletState wallet = const WalletState(),
]) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final cubit = HearthCubit(daemon);
  addTearDown(cubit.close);
  await tester.pumpWidget(
    MaterialApp(
      home: MultiBlocProvider(
        providers: [
          BlocProvider<HearthCubit>.value(value: cubit),
          BlocProvider<WalletCubit>(create: (_) => FixedWalletCubit(wallet)),
        ],
        child: const HearthScreen(),
      ),
    ),
  );
  await _settle(tester);
  await tester.tap(find.text('Trade'));
  await _settle(tester);
  return cubit;
}

/// The header animates forever, so `pumpAndSettle` never returns.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Finder _button(String label) => find.widgetWithText(ElevatedButton, label);

bool _enabled(WidgetTester tester, String label) =>
    tester.widget<ElevatedButton>(_button(label)).onPressed != null;

Future<void> _quote(WidgetTester tester, String amount) async {
  await tester.enterText(find.byType(TextField).first, amount);
  await tester.tap(_button('Quote XFG → HΞ∆T'));
  await _settle(tester);
}

void main() {
  test('amounts are parsed exactly or refused', () {
    expect(parseHearthAmount('10'), 100000000);
    expect(parseHearthAmount('0.0000001'), 1);
    expect(parseHearthAmount('922337203685.4775807'), 0x7fffffffffffffff);
    for (final text in [
      '0', '0.00000001', '1.', '.5', '1e3', '1,5', ' 1', '-1', '01', //
      '922337203685.4775808',
    ]) {
      expect(tryParseHearthAmount(text), isNull, reason: text);
    }
  });

  test('the order book aggregates levels and sizes bids in XFG', () async {
    final book = await _Daemon().getOrderbookState();
    expect(book.asks.single.amount, '30000000');
    expect(book.asks.single.orderCount, 2);
    expect(book.bids.single.amount, '10000000');
  });

  testWidgets('forms are closed before activation and without a height', (
    tester,
  ) async {
    for (final height in [1111110, null]) {
      await tester.pumpWidget(const SizedBox());
      await _show(tester, _Daemon()..height = height);
      expect(_enabled(tester, 'Quote XFG → HΞ∆T'), isFalse);
    }
  });

  testWidgets('a limit order offers selling only', (tester) async {
    await _show(tester, _Daemon());
    await tester.tap(find.text('Buy XFG'));
    await tester.tap(find.text('Limit'));
    await _settle(tester);
    expect(find.text('Buy XFG'), findsNothing);
    expect(_button('Place Sell Order'), findsOneWidget);
  });

  testWidgets('a quote dies on any edit and after 30 seconds', (tester) async {
    final cubit = await _show(tester, _Daemon());
    await _quote(tester, '10');
    expect(cubit.state.quote!.input, 100000000);

    await tester.enterText(find.byType(TextField).first, '11');
    await tester.pump();
    expect(cubit.state.quote, isNull);

    await _quote(tester, '10');
    await tester.tap(find.text('Buy XFG'));
    await tester.pump();
    expect(cubit.state.quote, isNull);

    await tester.tap(find.text('Sell XFG'));
    await _quote(tester, '10');
    await tester.pump(const Duration(seconds: 30));
    expect(cubit.state.quote, isNull);
  });

  String typedAmount(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField).first).controller!.text;

  testWidgets('percent buttons fill whole notes of the spendable balance', (
    tester,
  ) async {
    final cubit = await _show(
      tester,
      _Daemon(),
      const WalletState(
        balance: 990000000,
        unlockedBalance: 100309999,
        unlockedHeatBalance: 30350000,
        heatBalanceAvailable: true,
      ),
    );
    for (final (label, amount) in [
      ('25%', '2.5002000'),
      ('50%', '5.0004000'),
      ('75%', '7.5007000'),
      ('100%', '10.0009000'),
    ]) {
      await tester.tap(find.text(label));
      await tester.pump();
      expect(typedAmount(tester), amount, reason: label);
    }

    await _quote(tester, '10');
    await tester.tap(find.text('50%'));
    await tester.pump();
    expect(cubit.state.quote, isNull);

    await tester.tap(find.text('Buy XFG'));
    await tester.pump();
    await tester.tap(find.text('50%'));
    await tester.pump();
    expect(typedAmount(tester), '1.5100000');
    await tester.tap(find.text('100%'));
    await tester.pump();
    expect(typedAmount(tester), '3.0300000');
  });

  testWidgets('percent buttons say why there is nothing to sell', (
    tester,
  ) async {
    await _show(tester, _Daemon(), const WalletState(unlockedBalance: 300999));
    await tester.tap(find.text('100%'));
    await tester.pump();
    expect(typedAmount(tester), isEmpty);
    expect(find.textContaining('No XFG to sell'), findsOneWidget);

    await tester.tap(find.text('Buy XFG'));
    await tester.pump();
    await tester.tap(find.text('100%'));
    await tester.pump();
    expect(typedAmount(tester), isEmpty);
    expect(find.textContaining('has not been read yet'), findsOneWidget);
  });

  testWidgets('a reply for an edited amount is discarded', (tester) async {
    final daemon = _Daemon()..quoteGate = Completer<void>();
    final cubit = await _show(tester, daemon);
    await _quote(tester, '10');
    await tester.enterText(find.byType(TextField).first, '11');
    daemon.quoteGate.complete();
    await _settle(tester);
    expect(cubit.state.quote, isNull);
  });

  testWidgets('confirm sends the quote once and shows the result', (
    tester,
  ) async {
    final daemon = _Daemon()..swapGate = Completer<void>();
    await _show(tester, daemon);
    await _quote(tester, '10');
    expect(find.text('You receive at least'), findsOneWidget);
    await tester.ensureVisible(_button('Confirm Swap'));
    await _settle(tester);
    await tester.tap(_button('Confirm Swap'));
    await _settle(tester);
    expect(daemon.swaps, isEmpty);

    await tester.tap(_button('Confirm'));
    await tester.pump();
    final sending = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(ElevatedButton),
    );
    expect(tester.widget<ElevatedButton>(sending).onPressed, isNull);
    await tester.tapAt(const Offset(5, 5));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);

    daemon.swapGate.complete();
    await _settle(tester);
    expect(daemon.swaps, [(true, 100000000, 12235954)]);
    expect(find.text('abc123'), findsOneWidget);
  });

  testWidgets('going back from the confirm step keeps what was typed', (
    tester,
  ) async {
    await _show(tester, _Daemon());
    await tester.tap(find.text('Liquidity'));
    await _settle(tester);
    await tester.tap(find.text('Add Liquidity'));
    await _settle(tester);
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, '8');
    await tester.enterText(fields.last, '1');
    await tester.tap(_button('Add'));
    await _settle(tester);
    await tester.tap(find.text('Back'));
    await _settle(tester);
    expect(fields, findsNWidgets(2));
    expect(find.text('8'), findsOneWidget);
  });

  Future<void> reviewDeposit(WidgetTester tester, _Daemon daemon) async {
    await _show(tester, daemon);
    await tester.tap(find.text('Liquidity'));
    await _settle(tester);
    await tester.tap(find.text('Add Liquidity'));
    await _settle(tester);
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, '8');
    await tester.enterText(fields.last, '1');
    await tester.tap(_button('Add'));
    await _settle(tester);
  }

  testWidgets('a deposit is sent for the shares the user confirmed', (
    tester,
  ) async {
    final daemon = _Daemon();
    await reviewDeposit(tester, daemon);
    expect(find.text('2.8284271'), findsOneWidget);
    expect(find.text('0.00%'), findsOneWidget);
    expect(find.text('2 other nodes'), findsOneWidget);
    expect(daemon.deposits, isEmpty);
    await tester.tap(_button('Confirm'));
    await _settle(tester);
    expect(daemon.deposits, [(80000000, 10000000, 28284271, false)]);
  });

  testWidgets('a deposit only one node vouches for says so first', (
    tester,
  ) async {
    final daemon = _Daemon()
      ..shares = const HearthEstimate(
        amount: 14142135,
        otherNodes: 0,
        singleNode: true,
      );
    await reviewDeposit(tester, daemon);
    expect(find.textContaining('Nobody. Only the node'), findsOneWidget);
    expect(find.text('100.00%'), findsOneWidget);
    await tester.tap(_button('Confirm'));
    await _settle(tester);
    expect(daemon.deposits.single.$4, isTrue);
  });

  testWidgets('a swap and a withdrawal say when only one node answered', (
    tester,
  ) async {
    final daemon = _Daemon()
      ..shares = const HearthEstimate(
        amount: 80000000,
        otherNodes: 0,
        singleNode: true,
      );
    await _show(tester, daemon);
    await _quote(tester, '10');
    await tester.ensureVisible(_button('Confirm Swap'));
    await _settle(tester);
    await tester.tap(_button('Confirm Swap'));
    await _settle(tester);
    expect(find.textContaining('Nobody. Only the node'), findsNWidgets(2));
    await tester.tap(_button('Confirm'));
    await _settle(tester);
    expect(daemon.consents, [true]);
    await tester.tap(find.text('Close'));
    await _settle(tester);

    await tester.tap(find.text('Liquidity'));
    await _settle(tester);
    await tester.tap(find.text('Withdraw Earnings'));
    await _settle(tester);
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), '1');
    await tester.enterText(fields.at(1), '2');
    await tester.enterText(fields.at(2), '3');
    await tester.tap(_button('Withdraw'));
    await _settle(tester);
    expect(find.textContaining('Nobody. Only the node'), findsOneWidget);
    await tester.tap(_button('Confirm'));
    await _settle(tester);
    expect(daemon.withdrawals, [(10000000, 20000000, 30000000, true)]);
  });

  testWidgets('a waiting transaction is released only once it may be', (
    tester,
  ) async {
    final daemon = _Daemon()
      ..unmined = const [
        UnminedTransaction(txHash: 'young', releasableInSecs: 3601),
      ];
    final cubit = await _show(tester, daemon);
    await tester.tap(find.text('My Orders'));
    await _settle(tester);
    final release = find.widgetWithText(TextButton, 'Release');
    expect(tester.widget<TextButton>(release).onPressed, isNull);
    expect(find.textContaining('about 2 h'), findsOneWidget);

    daemon.unmined = const [
      UnminedTransaction(txHash: 'old', releasableInSecs: 0),
    ];
    await cubit.refresh();
    await _settle(tester);
    await tester.tap(release);
    await _settle(tester);
    expect(find.textContaining('does not cancel it'), findsOneWidget);
    expect(daemon.released, isEmpty);
    await tester.tap(_button('Confirm'));
    await _settle(tester);
    expect(daemon.released, ['old']);
  });

  test('an expired quote is not sent', () {
    final daemon = _Daemon();
    final cubit = HearthCubit(daemon);
    final stale = HearthQuote(
      sellXfg: true,
      input: 1,
      checked: const HearthEstimate(
        amount: 100,
        otherNodes: 1,
        singleNode: false,
      ),
      fee: 0,
      priceImpactBps: 0,
      fetchedAt: DateTime.now().subtract(const Duration(seconds: 30)),
    );
    expect(() => cubit.executeSwap(stale), throwsA(isA<DaemonException>()));
    expect(daemon.swaps, isEmpty);
  });
}
