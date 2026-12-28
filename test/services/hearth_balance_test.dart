import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/fuego_rpc_service.dart';
import 'package:fuego/services/walletd_auth.dart';

Future<FuegoRPCService> _walletdReporting(Map<String, Object> balance) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({'result': balance}));
    await request.response.close();
  });
  return FuegoRPCService(host: '127.0.0.1', port: server.port);
}

const _reported = {
  'availableBalance': 1,
  'unlockedHeatBalance': 25,
  'lockedHeatBalance': 7,
  'lpShares': 99,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  setUp(WalletdAuth.load);

  test('HEAT and LP balances come from walletd', () async {
    final walletd = await _walletdReporting(_reported);
    final balance = await walletd.getHeatBalance();
    expect(balance, (unlockedHeat: 25, lockedHeat: 7, lpShares: 99));
  });

  for (final field in [
    'unlockedHeatBalance',
    'lockedHeatBalance',
    'lpShares',
  ]) {
    test('a missing $field is not read as zero', () async {
      final walletd = await _walletdReporting({..._reported}..remove(field));
      await expectLater(
        walletd.getHeatBalance(),
        throwsA(isA<FuegoRPCException>()),
      );
    });
  }
}
