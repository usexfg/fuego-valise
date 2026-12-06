import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/network_config.dart';
import 'package:fuego/screens/settings/swap_settings_screen.dart';
import 'package:fuego/services/evm_account_service.dart';
import 'package:fuego/services/evm_endpoint_overrides.dart';
import 'package:fuego/services/swap_config_service.dart';

const _secureChannel = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');

const _accountId = 'treasury';
const _privateKey =
    '4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318';

late Directory _documents;
late Map<String, String> _secrets;

/// The settings screen and the account registry share platform storage, so
/// both channels answer from a temp directory and an in-memory map.
void _installFakes() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger
    ..setMockMethodCallHandler(_pathChannel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return _documents.path;
      }
      return null;
    })
    ..setMockMethodCallHandler(_secureChannel, (call) async {
      final arguments = ((call.arguments as Map?) ?? {})
          .cast<String, dynamic>();
      final key = arguments['key'] as String?;
      switch (call.method) {
        case 'read':
          return _secrets[key];
        case 'write':
          _secrets[key!] = arguments['value'] as String;
          return null;
        case 'readAll':
          return Map<String, String>.of(_secrets);
        case 'containsKey':
          return _secrets.containsKey(key);
        case 'delete':
          _secrets.remove(key);
          return null;
        case 'deleteAll':
          _secrets.clear();
          return null;
      }
      return null;
    });
}

/// A saved local wallet, written straight to the registry so the test does no
/// real file I/O inside the widget fake-async zone.
void _seedWallet() {
  final registry = {
    'accounts': [
      {
        'id': _accountId,
        'name': 'Treasury',
        'chainKey': 'eth',
        'address': EvmAccountService.deriveAddress(_privateKey),
        'createdAt': 1700000000000,
        'kind': 'local',
      },
    ],
    'active': _accountId,
  };
  File(
    '${_documents.path}/fuego_evm_accounts.json',
  ).writeAsStringSync(jsonEncode(registry));
  _secrets['fuego_evm_key_$_accountId'] = _privateKey;
}

/// [EvmAccountService.init] reads the registry from disk, so it has to run
/// outside the fake-async zone the widget test body executes in.
Future<EvmAccountService> _wallet(WidgetTester tester) async {
  final accounts = EvmAccountService();
  await tester.runAsync(accounts.init);
  return accounts;
}

Future<void> _pumpSettings(
  WidgetTester tester,
  EvmAccountService accounts,
) async {
  tester.view.physicalSize = const Size(520, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      home: RepositoryProvider<EvmAccountService>.value(
        value: accounts,
        child: const SwapSettingsScreen(networkConfig: NetworkConfig.mainnet),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openEthereum(WidgetTester tester) async {
  await tester.ensureVisible(find.text('Ethereum'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Ethereum'));
  await tester.pumpAndSettle();
}

List<TextField> _visibleFields(WidgetTester tester) =>
    tester.widgetList<TextField>(find.byType(TextField)).toList();

void main() {
  setUp(() {
    _documents = Directory.systemTemp.createTempSync('swap_settings_test');
    _secrets = {};
    _installFakes();
    _seedWallet();
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger
      ..setMockMethodCallHandler(_secureChannel, null)
      ..setMockMethodCallHandler(_pathChannel, null);
    EvmEndpointOverrides.clear();
    if (_documents.existsSync()) _documents.deleteSync(recursive: true);
  });

  testWidgets(
    'shows the saved fallback and hands both endpoints to the wallet',
    (tester) async {
      _secrets['swap_rpc_url_eth'] = 'https://primary.example';
      _secrets[SwapConfigService.rpcFallbackStorageKey('eth')] =
          'https://fallback.example';
      final accounts = await _wallet(tester);

      await _pumpSettings(tester, accounts);
      await _openEthereum(tester);

      final fields = _visibleFields(tester);
      final primary = fields.singleWhere(
        (field) =>
            field.decoration?.hintText == 'https://ethereum-rpc.publicnode.com',
      );
      final fallback = fields.singleWhere(
        (field) => field.decoration?.hintText == 'https://...',
      );
      expect(primary.controller?.text, 'https://primary.example');
      expect(fallback.controller?.text, 'https://fallback.example');
      expect(EvmEndpointOverrides.forChain('eth'), [
        'https://primary.example',
        'https://fallback.example',
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('prefills the active wallet key and chain ID without typing', (
    tester,
  ) async {
    final accounts = await _wallet(tester);

    await _pumpSettings(tester, accounts);
    await _openEthereum(tester);

    final fields = _visibleFields(tester);
    final keyField = fields.singleWhere((field) => field.obscureText);
    expect(keyField.controller?.text, _privateKey);
    final chainId = fields.singleWhere(
      (field) => field.decoration?.hintText == '1',
    );
    expect(chainId.controller?.text, '1');
    expect(tester.takeException(), isNull);
  });
}
