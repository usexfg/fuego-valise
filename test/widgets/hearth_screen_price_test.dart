import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/hearth/hearth_cubit.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/models/heat_amm.dart';
import 'package:fuego/screens/fuego/hearth/hearth_screen.dart';
import 'package:fuego/services/fuego_daemon_client.dart';

import 'fixed_wallet_cubit.dart';

class _FixedHearthCubit extends HearthCubit {
  _FixedHearthCubit(HearthState fixed) : super(FuegoDaemonClient()) {
    emit(fixed);
  }

  @override
  Future<void> loadPool() async {}
}

HearthState _launchPool({double? heatUsd}) => HearthState(
  pool: PoolInfo.fromJson(const {
    'reserve_xfg': 80000000000,
    'reserve_heat': 10000000000,
    'spot_price': 1250000,
  }),
  heatUsd: heatUsd,
);

Future<void> _show(
  WidgetTester tester,
  HearthState state, {
  WalletState wallet = const WalletState(),
}) async {
  tester.view.physicalSize = const Size(900, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: MultiBlocProvider(
        providers: [
          BlocProvider<HearthCubit>(create: (_) => _FixedHearthCubit(state)),
          BlocProvider<WalletCubit>(create: (_) => FixedWalletCubit(wallet)),
        ],
        child: const HearthScreen(),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('own LP shares are shown, and unread ones are not a zero', (
    tester,
  ) async {
    await _show(
      tester,
      _launchPool(),
      wallet: const WalletState(lpShares: 12345678, heatBalanceAvailable: true),
    );
    expect(find.text('1.2345678'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _show(tester, _launchPool());
    expect(find.text('?'), findsOneWidget);
  });

  testWidgets('the launch pool reads 0.1250 HEAT and 0.1975 dollars', (
    tester,
  ) async {
    await _show(tester, _launchPool(heatUsd: 1.58));
    expect(find.textContaining('1 XFG ≈ 0.1250'), findsOneWidget);
    expect(find.text(r'XFG = $0.1975'), findsOneWidget);
    expect(find.textContaining('8.00 XFG / 1'), findsOneWidget);
    expect(find.textContaining('1250000'), findsNothing);
  });

  testWidgets('no HEAT value leaves dollars blank, never zero', (tester) async {
    await _show(tester, _launchPool());
    expect(find.text('XFG = —'), findsOneWidget);
    expect(find.textContaining(r'$'), findsNothing);
  });

  testWidgets('no pool price shows the launch rate as such', (tester) async {
    await _show(tester, const HearthState(heatUsd: 1.58));
    expect(find.textContaining('Launch rate 0.1250'), findsOneWidget);
    expect(find.text('XFG = —'), findsOneWidget);
  });
}
