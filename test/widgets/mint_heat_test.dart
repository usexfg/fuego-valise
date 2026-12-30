import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/core/daemon_client.dart';
import 'package:fuego/models/heat_amm.dart';
import 'package:fuego/models/hearth_estimate.dart';
import 'package:fuego/screens/transactions/mint_heat_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'fixed_wallet_cubit.dart';

class _MintingWallet extends FixedWalletCubit {
  _MintingWallet(this.estimate)
    : super(const WalletState(unlockedBalance: 10000000000));

  final HearthEstimate estimate;
  final estimated = <int>[];
  final mints = <(int, HearthEstimate, String)>[];

  @override
  Future<HeatMetrics> getHeatMetrics() async => HeatMetrics.fromJson(const {
    'redemption_price_num': 1,
    'redemption_price_denom': 8,
  });

  @override
  Future<HearthEstimate> estimateMintHeat(int xfgBurned) async {
    estimated.add(xfgBurned);
    return estimate;
  }

  @override
  Future<String> mintHeat({
    required int xfgBurned,
    required HearthEstimate confirmed,
    required String pin,
  }) async {
    mints.add((xfgBurned, confirmed, pin));
    return 'mint123';
  }
}

Future<void> _review(WidgetTester tester, _MintingWallet wallet) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  addTearDown(wallet.close);
  await tester.pumpWidget(
    MaterialApp(
      home: BlocProvider<WalletCubit>.value(
        value: wallet,
        child: const MintHeatScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextFormField), '100');
  await tester.tap(find.byType(ElevatedButton).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a mint shows and sends the checked figure', (tester) async {
    const estimate = HearthEstimate(
      amount: 123750000,
      otherNodes: 1,
      singleNode: false,
    );
    final wallet = _MintingWallet(estimate);
    await _review(tester, wallet);
    expect(wallet.estimated, [1000000000]);
    expect(find.text('12.3750000 ΗΞΔŦ'), findsOneWidget);
    expect(find.text('from 0.0008000 XFG'), findsOneWidget);
    expect(find.text('Checked by: 1 other node'), findsOneWidget);
    expect(wallet.mints, isEmpty);

    await tester.tap(find.text('Confirm & Mint'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '1234');
    await tester.tap(find.text('Authorize'));
    await tester.pumpAndSettle();
    expect(wallet.mints, [(1000000000, estimate, '1234')]);
    expect(find.textContaining('At least 12.3750000'), findsOneWidget);
  });

  testWidgets('a mint only one node vouches for says so first', (tester) async {
    await _review(
      tester,
      _MintingWallet(
        const HearthEstimate(amount: 1, otherNodes: 0, singleNode: true),
      ),
    );
    expect(find.textContaining('Nobody. Only the node'), findsOneWidget);
  });

  test('a mint reaches the walletd method that exists', () async {
    final calls = <Map<String, dynamic>>[];
    final client = FuegoDaemonClient(
      client: MockClient((request) async {
        expect(request.url.host, '127.0.0.1');
        calls.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(
          jsonEncode({
            'result': {
              'amount': 9,
              'otherNodes': 0,
              'singleNode': true,
              'txHash': 'mint123',
            },
          }),
          200,
        );
      }),
    );
    final estimate = await client.estimateMintHeat(5);
    expect(await client.mintHeat(xfgBurned: 5, confirmed: estimate), 'mint123');
    expect(calls.map((c) => (c['method'], c['params'].toString())), [
      ('estimate_mint_heat', {'xfg_burned': 5}.toString()),
      (
        'mint_heat',
        {'xfg_burned': 5, 'min_heat': 9, 'accept_single_node': true}.toString(),
      ),
    ]);
  });

  testWidgets('a mint outlasts a node that takes a minute', (tester) async {
    final client = FuegoDaemonClient(
      client: MockClient((_) async {
        await Future<void>.delayed(const Duration(seconds: 65));
        return http.Response('{"result": {"txHash": "slow"}}', 200);
      }),
    );
    String? txHash;
    client
        .mintHeat(
          xfgBurned: 5,
          confirmed: const HearthEstimate(
            amount: 9,
            otherNodes: 1,
            singleNode: false,
          ),
        )
        .then((sent) => txHash = sent);
    await tester.pump(const Duration(seconds: 66));
    expect(txHash, 'slow');
  });

  test('fees per share expose a node that hides shares', () {
    expect(
      feesPerSharePercent(xfg: 80000000, heat: 10000000, shares: 14142135),
      closeTo(100, 0.01),
    );
  });
}
