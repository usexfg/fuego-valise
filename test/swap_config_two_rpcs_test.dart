import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/chain_registry.g.dart';
import 'package:fuego/services/swap_config_service.dart';

const String _key =
    '4c0883a69102937d6231471b5dbb6204fe512961708279f2e4e2f7c1b9e4a3c1';

SwapChainConfig _chainConfig({String? fallback}) => SwapChainConfig(
  wif: _key,
  rpcUrl: 'https://primary.example/rpc',
  rpcUrlFallback: fallback,
  chainId: kChainIds['arb'],
  htlcRegistry: '0xcef71d1a85d98f0d9ce242b41bbd9fd5d99aefeb',
);

void main() {
  group('SwapChainConfig carries the second endpoint', () {
    test('json round-trip keeps rpcUrlFallback', () {
      final restored = SwapChainConfig.fromJson(
        _chainConfig(fallback: 'https://fallback.example/rpc').toJson(),
      );
      expect(restored.rpcUrl, 'https://primary.example/rpc');
      expect(restored.rpcUrlFallback, 'https://fallback.example/rpc');
    });

    test('an unset fallback stays null, not an empty string', () {
      final restored = SwapChainConfig.fromJson(_chainConfig().toJson());
      expect(restored.rpcUrlFallback, isNull);
      expect(restored.toJson().containsKey('rpcUrlFallback'), isFalse);
    });
  });

  group('buildConfig', () {
    test('keeps one daemon rpc_url and does not invent a fallback key', () {
      final built = SwapConfigService.buildConfig(
        network: 'mainnet',
        chains: {'arb': _chainConfig(fallback: 'https://fallback.example/rpc')},
      );
      final chain = (built['evm_chains'] as Map)['arb'] as Map;
      expect(chain['rpc_url'], 'https://primary.example/rpc');
      expect(chain.containsKey('rpc_url_fallback'), isFalse);
    });

    test('a typed primary URL wins over the shipped one', () {
      final built = SwapConfigService.buildConfig(
        network: 'mainnet',
        chains: {
          'arb': SwapChainConfig(
            wif: _key,
            rpcUrl: 'https://mine.example/rpc',
            chainId: kChainIds['arb'],
            htlcRegistry: '0xcef71d1a85d98f0d9ce242b41bbd9fd5d99aefeb',
          ),
        },
      );
      final chain = (built['evm_chains'] as Map)['arb'] as Map;
      expect(chain['rpc_url'], 'https://mine.example/rpc');
    });

    test('rejects a fallback that is not an HTTP(S) URL', () {
      expect(
        () => SwapConfigService.buildConfig(
          network: 'mainnet',
          chains: {'arb': _chainConfig(fallback: 'fallback.example')},
        ),
        throwsA(
          isA<ArgumentError>().having(
            (error) => error.message,
            'message',
            contains('fallback RPC URL must be HTTP(S)'),
          ),
        ),
      );
    });
  });

  group('walletEndpoints', () {
    test('orders primary first and drops blanks and repeats', () {
      expect(
        SwapConfigService.walletEndpoints(
          primary: 'https://a.example',
          fallback: ' https://b.example ',
        ),
        ['https://a.example', 'https://b.example'],
      );
      expect(
        SwapConfigService.walletEndpoints(
          primary: 'https://a.example',
          fallback: 'https://a.example',
        ),
        ['https://a.example'],
      );
      expect(SwapConfigService.walletEndpoints(primary: '  '), isEmpty);
    });

    test('the storage key is per chain', () {
      expect(
        SwapConfigService.rpcFallbackStorageKey('arb'),
        'swap_rpc_url_fallback_arb',
      );
    });
  });
}
