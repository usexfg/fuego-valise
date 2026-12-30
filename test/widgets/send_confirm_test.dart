import 'package:fuego/core/constants.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/screens/transactions/send_screen.dart';

import 'fixed_wallet_cubit.dart';

const _funded = WalletState(
  balance: 1000001234,
  unlockedBalance: 1000001234,
  unlockedHeatBalance: 15412345,
);

final _recipient = 'fire${'a1B2c3D4' * 11}wxyzQR';

Future<void> _trySend(
  WidgetTester tester,
  String address, {
  String coin = 'XFG',
  String amount = '1.5',
}) async {
  tester.view.physicalSize = const Size(900, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: BlocProvider<WalletCubit>(
        create: (_) => FixedWalletCubit(_funded),
        child: const SendScreen(),
      ),
    ),
  );
  if (coin != 'XFG') {
    await tester.tap(find.text(coin).first);
    await tester.pump();
  }
  await tester.enterText(find.byType(TextFormField).first, address);
  await tester.enterText(find.byType(TextFormField).at(1), amount);
  await tester.pump();
  await tester.tap(find.widgetWithText(ElevatedButton, 'Send $coin'));
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('the confirm step shows every character of the address', (
    tester,
  ) async {
    expect(_recipient.length, 98);
    await _trySend(tester, _recipient);
    final shown = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text(_recipient),
    );
    expect(shown, findsOneWidget);
    final paragraph = tester.widget<Text>(shown);
    expect(paragraph.maxLines, isNull);
    expect(paragraph.overflow, isNull);
  });

  testWidgets('a whole ΗΞΔŦ balance can be sent and its fee is XFG', (
    tester,
  ) async {
    await _trySend(tester, _recipient, coin: 'ΗΞΔŦ');
    expect(find.text('from 0.0008000 XFG'), findsOneWidget);
    expect(find.text('1.5000000 ΗΞΔŦ + fee'), findsOneWidget);
  });

  testWidgets('ΗΞΔŦ below its smallest note is refused before the PIN', (
    tester,
  ) async {
    await _trySend(tester, _recipient, coin: 'ΗΞΔŦ', amount: '1.005');
    expect(find.text(heatStepRule), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('MAX is payable in notes and leaves room for the fee', (
    tester,
  ) async {
    await _trySend(tester, 'someone@example.com', coin: 'ΗΞΔŦ');
    await tester.tap(find.text('MAX'));
    await tester.pump();
    expect(find.text('1.5400000'), findsOneWidget);
    await tester.tap(find.text('XFG').first);
    await tester.pump();
    await tester.tap(find.text('MAX'));
    await tester.pump();
    expect(find.text('99.9701000'), findsOneWidget);
  });

  testWidgets('an unresolved alias cannot reach the confirm step', (
    tester,
  ) async {
    await _trySend(tester, 'someone@example.com');
    expect(find.byType(AlertDialog), findsNothing);
  });
}
