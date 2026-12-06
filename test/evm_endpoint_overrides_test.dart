import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/chain_registry.g.dart';
import 'package:fuego/services/erc20_service.dart';
import 'package:fuego/services/evm_endpoint_overrides.dart';
import 'package:fuego/services/swap_config_service.dart';
import 'package:fuego/services/web3_multi_chain_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(EvmEndpointOverrides.clear);

  group('EvmEndpointOverrides', () {
    test('remembers a pair in order and forgets blanks and duplicates', () {
      EvmEndpointOverrides.remember('ETH', [
        ' https://a.example ',
        '',
        'https://b.example',
        'https://a.example',
      ]);

      expect(EvmEndpointOverrides.forChain('eth'), [
        'https://a.example',
        'https://b.example',
      ]);
      expect(EvmEndpointOverrides.forChain('arb'), isNull);
    });

    test(
      'an empty list clears the chain instead of setting a blank endpoint',
      () {
        EvmEndpointOverrides.remember('eth', ['https://a.example']);
        EvmEndpointOverrides.remember('eth', ['  ']);
        expect(EvmEndpointOverrides.forChain('eth'), isNull);
      },
    );

    test('a new wallet service uses the remembered pair', () {
      EvmEndpointOverrides.remember('eth', [
        'https://primary.example',
        'https://fallback.example',
      ]);

      final service = Web3MultiChainService();
      addTearDown(service.dispose);
      expect(service.poolFor('eth')?.urls, [
        'https://primary.example',
        'https://fallback.example',
      ]);
      // Untouched chains keep the endpoints shipped in chains.yaml.
      expect(service.poolFor('arb')?.urls, kChainRpcLists['arb']);
    });

    test(
      'the token service sends to the remembered pair, not shipped RPCs',
      () {
        EvmEndpointOverrides.remember('eth', [
          'https://primary.example',
          'https://fallback.example',
        ]);

        final service = Erc20Service();
        addTearDown(service.dispose);
        expect(service.poolFor('eth').urls, [
          'https://primary.example',
          'https://fallback.example',
        ]);
      },
    );

    test('resetting an endpoint keeps the configured pair', () {
      EvmEndpointOverrides.remember('eth', [
        'https://primary.example',
        'https://fallback.example',
      ]);

      final service = Web3MultiChainService();
      addTearDown(service.dispose);
      service.setEvmRpc('eth', '');
      expect(service.poolFor('eth')?.urls, [
        'https://primary.example',
        'https://fallback.example',
      ]);
    });

    test(
      'only https (or loopback http) endpoints are accepted as settings',
      () {
        expect(SwapConfigService.isUsableRpcUrl('https://rpc.example'), isTrue);
        expect(
          SwapConfigService.isUsableRpcUrl('http://127.0.0.1:8545'),
          isTrue,
        );
        expect(
          SwapConfigService.isUsableRpcUrl('http://192.168.1.10:8545'),
          isFalse,
        );
        expect(SwapConfigService.isUsableRpcUrl('rpc.example'), isFalse);
      },
    );

    test('startup load records every saved pair before any screen opens', () {
      EvmEndpointOverrides.applyPersisted({
        'swap_rpc_url_eth': 'https://primary.example',
        SwapConfigService.rpcFallbackStorageKey('eth'):
            'https://fallback.example',
        'swap_rpc_url_arb': 'https://arb-primary.example',
        // SOL is not an EVM chain and has no endpoint pool of its own here.
        'swap_rpc_url_sol': 'http://127.0.0.1:8899',
      });

      final service = Web3MultiChainService();
      addTearDown(service.dispose);
      expect(service.poolFor('eth')?.urls, [
        'https://primary.example',
        'https://fallback.example',
      ]);
      expect(service.poolFor('arb')?.urls, ['https://arb-primary.example']);
      // Chains without a saved pair keep the endpoints shipped in chains.yaml.
      expect(service.poolFor('base')?.urls, kChainRpcLists['base']);
    });

    test('a blank saved pair leaves the shipped endpoints alone', () {
      EvmEndpointOverrides.applyPersisted({
        'swap_rpc_url_eth': '   ',
        SwapConfigService.rpcFallbackStorageKey('eth'): '',
      });

      expect(EvmEndpointOverrides.forChain('eth'), isNull);
      final service = Web3MultiChainService();
      addTearDown(service.dispose);
      expect(service.poolFor('eth')?.urls, kChainRpcLists['eth']);
    });

    test('loadPersisted reads the saved pair out of secure storage', () async {
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'readAll') return null;
        return <String, String>{
          'swap_rpc_url_eth': 'https://primary.example',
          SwapConfigService.rpcFallbackStorageKey('eth'):
              'https://fallback.example',
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await EvmEndpointOverrides.loadPersisted();

      expect(EvmEndpointOverrides.forChain('eth'), [
        'https://primary.example',
        'https://fallback.example',
      ]);
    });

    test('clearing the override restores the shipped endpoints', () {
      EvmEndpointOverrides.remember('eth', ['https://primary.example']);
      EvmEndpointOverrides.clear();

      final service = Web3MultiChainService();
      addTearDown(service.dispose);
      expect(service.poolFor('eth')?.urls, kChainRpcLists['eth']);
    });
  });
}
