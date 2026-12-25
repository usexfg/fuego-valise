import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/screens/transactions/send_screen.dart';

class _Wallet extends Cubit<WalletState> implements WalletCubit {
  _Wallet()
    : super(
        const WalletState(balance: 1000000000, unlockedBalance: 1000000000),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _recipient = 'fire${'a1B2c3D4' * 11}wxyzQR';

Future<void> _trySend(WidgetTester tester, String address) async {
  tester.view.physicalSize = const Size(900, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: BlocProvider<WalletCubit>(
        create: (_) => _Wallet(),
        child: const SendScreen(),
      ),
    ),
  );
  await tester.enterText(find.byType(TextFormField).first, address);
  await tester.enterText(find.byType(TextFormField).at(1), '1.5');
  await tester.pump();
  await tester.tap(find.widgetWithText(ElevatedButton, 'Send XFG'));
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

  testWidgets('an unresolved alias cannot reach the confirm step', (
    tester,
  ) async {
    await _trySend(tester, 'someone@example.com');
    expect(find.byType(AlertDialog), findsNothing);
  });
}
