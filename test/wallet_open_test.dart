import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/core/core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Daemon extends Fake implements FuegoDaemonClient {
  bool? open = true;

  @override
  Future<bool> walletStatus() async => open ?? (throw StateError('down'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the wallet is open only while walletd says so', () async {
    SharedPreferences.setMockInitialValues({});
    final daemon = _Daemon();
    final cubit = WalletCubit(daemon, backendReady: Completer<void>().future);
    expect(cubit.state.walletOpen, isFalse);

    await cubit.checkWalletOpen();
    expect(cubit.state.walletOpen, isTrue);

    daemon.open = null;
    await cubit.checkWalletOpen();
    expect(cubit.state.walletOpen, isFalse);
    await cubit.close();
  });
}
