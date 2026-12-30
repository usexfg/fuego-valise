import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';
import 'package:fuego/core/daemon_client.dart';
import 'package:fuego/services/fuego_vault_service.dart';
import 'package:fuego/services/walletd_auth.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Vault implements FuegoVaultService {
  @override
  bool isUnlocked = true;
  @override
  String cachedAddress = 'fireA';
  @override
  String get address => cachedAddress;
  @override
  String getSeed() => '11' * 32;
  @override
  String? get viewSecretKey => 'aa';
  @override
  String? get spendPublicKey => 'bb';
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Answers as walletd does: 401 without the token, 409 with no wallet open.
class _Walletd {
  bool isRunning = true;
  bool asksForToken = true;
  bool hasWallet = false;
  String node = 'ready';
  int height = 10;
  int balance = 500;
  final calls = <String>[];

  http.Client get client => MockClient((request) async {
    if (!isRunning) throw http.ClientException('connection refused');
    if (asksForToken &&
        request.headers['Authorization'] != 'Bearer ${WalletdAuth.token}') {
      return http.Response('', 401);
    }
    Object reply = const <String, dynamic>{};
    if (request.url.path == '/health') {
      reply = {
        'node': {'state': node, 'height': height, 'targetHeight': height},
        'wallet': hasWallet
            ? {'address': 'fireA', 'height': height, 'targetHeight': height}
            : null,
      };
    } else if (request.url.path == '/scan_balance') {
      calls.add('scan_balance');
      if (!hasWallet) return http.Response('', 409);
      reply = {'balance': balance, 'scanned_height': height};
    } else {
      final method = (jsonDecode(request.body) as Map)['method'] as String;
      calls.add(method);
      if (method == 'open_wallet') hasWallet = true;
      if (method == 'close_wallet') hasWallet = false;
      reply = {
        'result': {'address': 'fireA', 'items': <Object>[]},
      };
    }
    return http.Response(jsonEncode(reply), 200);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Walletd walletd;
  late _Vault vault;
  late WalletCubit cubit;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await WalletdAuth.load();
    walletd = _Walletd();
    vault = _Vault();
    cubit = WalletCubit(
      FuegoDaemonClient(client: walletd.client),
      vault: vault,
    );
    await cubit.refreshWallet();
  });
  tearDown(() => cubit.close());

  test(
    'neither seed nor token is sent before walletd holds its port',
    () async {
      final other = _Walletd()..asksForToken = false;
      WalletdAuth.walletdHoldsItsPort = () => false;
      addTearDown(() => WalletdAuth.walletdHoldsItsPort = () => true);
      final wallet = WalletCubit(
        FuegoDaemonClient(client: other.client),
        vault: vault,
      );
      addTearDown(wallet.close);
      await wallet.refreshWallet();
      await wallet.pollStatus();
      expect(wallet.state.isConnected, isTrue, reason: 'it did answer');
      expect(other.calls, isEmpty);
      expect(WalletdAuth.headersForHost('127.0.0.1'), isEmpty);
    },
  );

  test('the balance is read with the access token', () async {
    expect(cubit.state.balance, 500);
    await cubit.pollStatus();
    expect(cubit.state.isConnected, isTrue);
    expect(cubit.state.isSynced, isTrue);
  });

  test('a restarted walletd gets the wallet back', () async {
    walletd
      ..hasWallet = false
      ..calls.clear();
    await cubit.pollStatus();
    expect(walletd.hasWallet, isTrue);
    expect(walletd.calls, contains('open_wallet'));
    expect(cubit.state.balance, 500);
  });

  test('a new block re-reads the balance, an old one does not', () async {
    walletd.calls.clear();
    await cubit.pollStatus();
    await cubit.pollStatus();
    final atSameHeight = walletd.calls.where((c) => c == 'scan_balance').length;
    walletd
      ..height = 11
      ..balance = 700;
    await cubit.pollStatus();
    expect(atSameHeight, lessThanOrEqualTo(1));
    expect(cubit.state.balance, 700);
    expect(cubit.state.blockHeight, 11);
  });

  test('without an answer the wallet is not shown as connected', () async {
    walletd.isRunning = false;
    await cubit.pollStatus();
    expect(cubit.state.isConnected, isFalse);
    expect(cubit.state.isSynced, isFalse);
    expect(cubit.state.address, 'fireA');
    walletd.isRunning = true;
    await cubit.pollStatus();
    expect(cubit.state.isConnected, isTrue);
  });

  test('a node that lost the chain is not shown as connected', () async {
    walletd.node = 'unreachable';
    await cubit.pollStatus();
    expect(cubit.state.isConnected, isFalse);
    expect(cubit.state.isSynced, isFalse);
  });

  test('a wallet left open after a lock is closed', () async {
    vault.isUnlocked = false;
    await cubit.pollStatus();
    expect(walletd.hasWallet, isFalse);
  });

  test('another address does not keep the old balance', () async {
    vault.cachedAddress = 'testA';
    walletd.isRunning = false;
    await cubit.refreshWallet();
    expect(cubit.state.address, 'testA');
    expect(cubit.state.balance, 0);
    expect(cubit.state.unlockedBalance, 0);
  });
}
