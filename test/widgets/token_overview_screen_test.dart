import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/erc20/erc20_cubit.dart';
import 'package:fuego/models/erc20_token.dart';
import 'package:fuego/screens/tokens/token_overview_screen.dart';
import 'package:fuego/services/erc20_service.dart';
import 'package:fuego/services/evm_account_service.dart';
import 'package:fuego/services/evm_signer.dart';

const _walletKey =
    '1111111111111111111111111111111111111111111111111111111111111111';
const _spender = '0x3333333333333333333333333333333333333333';
final _wallet = EvmAccountService.deriveAddress(_walletKey);

class _Accounts extends EvmAccountService {
  _Accounts({this.hasAccount = true});

  final bool hasAccount;

  @override
  Future<void> init() async {}

  @override
  EvmAccount? get activeAccount => hasAccount
      ? EvmAccount(
          id: 'a',
          name: 'Treasury',
          chainKey: 'eth',
          address: _wallet,
          createdAt: 0,
        )
      : null;

  @override
  Future<EvmSigner> signerFor(
    String id, {
    ExternalSignerBridge? bridge,
  }) async => LocalEvmSigner(_walletKey);
}

class _Erc20 extends Erc20Service {
  final List<String> signed = [];

  @override
  Future<int> decimals({
    required String chainKey,
    required String tokenAddress,
  }) async => 6;

  @override
  Future<BigInt> allowance({
    required String chainKey,
    required String tokenAddress,
    required String owner,
    required String spender,
  }) async => BigInt.zero;

  @override
  Future<String> approveWithSigner({
    required EvmSigner signer,
    required String chainKey,
    required String tokenAddress,
    required String spender,
    required BigInt amountBaseUnits,
  }) async {
    signed.add('approve $spender $amountBaseUnits by ${signer.address}');
    return '0xhash';
  }
}

class _HolderCubit extends Erc20Cubit {
  _HolderCubit({required super.erc20, required super.accounts, this.holder}) {
    emit(state.copyWith(address: holder));
  }

  final String? holder;
}

const _token = Erc20Registry.usdcEth;

Future<String> _approve(Erc20Cubit cubit) => cubit.approveIfNeeded(
  token: _token,
  spender: _spender,
  amountDisplay: '2.5',
);

Future<Erc20Cubit> _openTransferCard(WidgetTester tester) async {
  tester.view.physicalSize = const Size(900, 6000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: RepositoryProvider<EvmAccountService>.value(
        value: _Accounts(),
        child: const TokenOverviewScreen(),
      ),
    ),
  );
  await tester.pump();
  final cubit = tester.element(find.byType(ListView).first).read<Erc20Cubit>();
  cubit.selectToken(_token);
  await tester.pumpAndSettle();
  expect(find.text('Approve HTLC'), findsOneWidget);
  return cubit;
}

Future<void> _tapApprove(WidgetTester tester) async {
  await tester.tap(find.text('Approve HTLC'));
  await tester.pump();
}

Future<void> _expectNotice(WidgetTester tester, String text) async {
  await tester.pump(const Duration(milliseconds: 300));
  expect(find.textContaining(text), findsOneWidget);
  expect(find.byType(AlertDialog), findsNothing);
  ScaffoldMessenger.of(
    tester.element(find.byType(ListView).first),
  ).removeCurrentSnackBar();
  await tester.pump();
}

void main() {
  group('signing', () {
    test(
      'goes through the active account for exactly the typed amount',
      () async {
        final erc20 = _Erc20();
        final cubit = _HolderCubit(
          erc20: erc20,
          accounts: _Accounts(),
          holder: _wallet,
        );
        await _approve(cubit);
        expect(erc20.signed, ['approve $_spender 2500000 by $_wallet']);
      },
    );

    test('is refused without an account', () async {
      final erc20 = _Erc20();
      final cubit = _HolderCubit(
        erc20: erc20,
        accounts: _Accounts(hasAccount: false),
        holder: _wallet,
      );
      await expectLater(_approve(cubit), throwsStateError);
      expect(erc20.signed, isEmpty);
    });

    test('is refused when another address is on screen', () async {
      final erc20 = _Erc20();
      final cubit = _HolderCubit(
        erc20: erc20,
        accounts: _Accounts(),
        holder: _spender,
      );
      await expectLater(_approve(cubit), throwsStateError);
      expect(erc20.signed, isEmpty);
    });
  });

  testWidgets('no field asks for a private key', (tester) async {
    await _openTransferCard(tester);
    expect(
      find.textContaining(RegExp('private key', caseSensitive: false)),
      findsNothing,
    );
    expect(
      find.byWidgetPredicate((w) => w is TextField && w.obscureText),
      findsNothing,
    );
  });

  testWidgets('approve refuses blanks and the token contract', (tester) async {
    await _openTransferCard(tester);
    final to = find.widgetWithText(TextField, 'To address');
    final amount = find.widgetWithText(TextField, 'Amount (USDC)');

    await _tapApprove(tester);
    await _expectNotice(tester, 'Enter a valid 0x address');

    await tester.enterText(to, _token.address);
    await _tapApprove(tester);
    await _expectNotice(tester, 'contract itself');

    await tester.enterText(
      to,
      '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAeD'.replaceFirst('aA', 'Aa'),
    );
    await _tapApprove(tester);
    await _expectNotice(tester, 'Enter a valid 0x address');

    await tester.enterText(to, _spender);
    for (final text in ['', '0', '0.000', '-1', '1e9']) {
      await tester.enterText(amount, text);
      await _tapApprove(tester);
      await _expectNotice(tester, 'Enter an amount greater than zero');
    }
  });

  testWidgets('approve shows the whole spender and amount before signing', (
    tester,
  ) async {
    await _openTransferCard(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'To address'),
      _spender,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Amount (USDC)'),
      '2.5',
    );
    await _tapApprove(tester);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(
      find.descendant(of: dialog, matching: find.text(_spender)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('2.5 USDC')),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });
}
