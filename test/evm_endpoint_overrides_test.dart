import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/chain_registry.g.dart';
import 'package:fuego/services/erc20_service.dart';
import 'package:fuego/services/evm_endpoint_overrides.dart';
import 'package:fuego/services/swap_config_service.dart';
import 'package:fuego/services/web3_multi_chain_service.dart';

void main() {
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

    test('clearing the override restores the shipped endpoints', () {
      EvmEndpointOverrides.remember('eth', ['https://primary.example']);
      EvmEndpointOverrides.clear();

      final service = Web3MultiChainService();
      addTearDown(service.dispose);
      expect(service.poolFor('eth')?.urls, kChainRpcLists['eth']);
    });
  });
}
