import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/dex/dex_cubit.dart';
import 'package:fuego/screens/dex/dex_screen.dart';
import 'package:fuego/screens/dex/peer_swap_screen.dart';
import 'package:fuego/utils/theme.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Records each request as its path, or its JSON-RPC method.
MockClient _recording(List<String> calls) => MockClient((request) async {
  final body = request.body.isEmpty ? null : jsonDecode(request.body) as Map;
  final method = body?['method'] as String?;
  calls.add(method ?? request.url.path);
  return http.Response(
    jsonEncode({
      'result': {
        if (method == 'getswapoffers' && body!['params']['pair'] == 1)
          'offers': [
            {'offerId': 'offer-1', 'pair': 1, 'amount': 20000000, 'rateNum': 5},
          ],
      },
    }),
    200,
  );
});

const _reads = {'/getinfo', 'getswapoffers', 'getswapprice'};

Future<void> _pump(
  WidgetTester tester,
  DexCubit cubit,
  Widget screen,
  Size size,
) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.darkTheme,
      home: BlocProvider<DexCubit>.value(
        value: cubit,
        child: Scaffold(body: screen),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  test('a phone sends no swap call', () async {
    final calls = <String>[];
    final cubit = DexCubit(viewOnly: true, httpClient: _recording(calls));
    await cubit.init(expectedNetwork: 'mainnet');
    final offer = cubit.state.offers.single;

    final actions = <String, Future<void> Function()>{
      'post': () => cubit.submitOffer(xfgAmount: 1, rateNum: 1),
      'cancel': () => cubit.cancelOffer(offerId: offer.offerId),
      'fill': () => cubit.requestSwap(
        offer: offer,
        amount: 1,
        takerPubKey: 'a',
        proofOfFunds: 'b',
      ),
      'initiate': () => cubit.initiateCrossChainSwap(
        pair: 'ETH',
        xfgAmount: '1',
        ctrAmount: '1',
        peer: 'p',
        expectedPeerPubkey: 'k',
      ),
      'accept': () => cubit.acceptSwap('s'),
      'refund': () => cubit.refundSpvSwap('s'),
      'timeouts': () => cubit.checkSpvTimeouts(),
    };
    for (final entry in actions.entries) {
      cubit.selectChain(cubit.state.selectedChain);
      await cubit.loadPrice();
      await entry.value();
      expect(cubit.state.error, swapsNeedDesktop, reason: entry.key);
    }

    expect(calls.toSet().difference(_reads), isEmpty);
    await cubit.close();
  });

  test('a phone can still take money out', () async {
    final cubit = DexCubit(viewOnly: true, httpClient: _recording([]));
    final errors = <String?>[];
    final watch = cubit.stream.listen((state) => errors.add(state.error));
    await cubit.evmClaimHtlc(privateKey: 'k', htlcAddress: 'a', preimage: 'p');
    await cubit.evmRefundHtlc(privateKey: 'k', htlcAddress: 'a');
    await Future<void>.delayed(Duration.zero);
    expect(errors, isNot(contains(swapsNeedDesktop)));

    Future<Object?> approve(BigInt amount) async {
      try {
        await cubit.ensureErc20Allowance(
          chain: 'eth',
          tokenAddress: 't',
          owner: 'o',
          spender: 's',
          privateKey: 'k',
          amountBaseUnits: amount,
        );
      } on StateError catch (error) {
        return error.message;
      }
      return null;
    }

    expect(await approve(BigInt.one), swapsNeedDesktop);
    expect(await approve(BigInt.zero), isNot(swapsNeedDesktop));
    await watch.cancel();
    await cubit.close();
  });

  testWidgets('phone says view only over empty lists and history', (
    tester,
  ) async {
    final cubit = DexCubit(viewOnly: true, httpClient: _recording([]));
    await _pump(tester, cubit, const DexScreen(), const Size(1280, 900));
    expect(find.text(swapsNeedDesktop), findsOneWidget);

    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
    expect(find.text('No recent trades'), findsOneWidget);
    expect(find.text(swapsNeedDesktop), findsOneWidget);
  });

  test('a desktop is not refused', () async {
    final cubit = DexCubit(viewOnly: false, httpClient: _recording([]));
    await cubit.acceptSwap('s');
    expect(cubit.state.error, isNot(swapsNeedDesktop));
    await cubit.close();
  });

  testWidgets('phone keeps offers and drops the swap actions', (tester) async {
    final cubit = DexCubit(viewOnly: true, httpClient: _recording([]));
    await tester.runAsync(() => cubit.init(expectedNetwork: 'mainnet'));
    await _pump(tester, cubit, const DexScreen(), const Size(1280, 900));

    expect(find.text('OFFERS (1)'), findsOneWidget);
    expect(find.text(swapsNeedDesktop), findsOneWidget);
    expect(find.text('FILL'), findsNothing);
    expect(find.text('CANCEL'), findsNothing);

    await tester.tap(find.text('Accept'));
    await tester.pumpAndSettle();
    expect(find.text('POST OFFER'), findsNothing);
    expect(find.text('REQUEST SWAP'), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('phone direct swap shows one line at 360 px', (tester) async {
    final cubit = DexCubit(viewOnly: true, httpClient: _recording([]));
    await _pump(tester, cubit, const PeerSwapScreen(), const Size(360, 720));

    expect(find.text(swapsNeedDesktop), findsOneWidget);
    expect(find.text('INITIATE SWAP'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
