import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/chain_registry.g.dart';
import 'package:fuego/utils/evm_explorer.dart';

const _hash =
    '0xABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB';
const _address = '0x3333333333333333333333333333333333333333';

void main() {
  group('EvmExplorer', () {
    test('builds a transaction link on the chain\'s own explorer', () {
      expect(
        EvmExplorer.txUrl('eth', _hash),
        'https://etherscan.io/tx/0x${'ab' * 32}',
      );
      expect(
        EvmExplorer.txUrl('arb', _hash),
        'https://arbiscan.io/tx/0x${'ab' * 32}',
      );
      // The chain key is matched case-insensitively and the result is
      // lowercased, so a mixed-case paste cannot produce a 404.
      expect(
        EvmExplorer.txUrl('BASE', _hash),
        contains('basescan.org/tx/0xab'),
      );
    });

    test('builds an address link', () {
      expect(
        EvmExplorer.addressUrl('poly', _address),
        'https://polygonscan.com/address/$_address',
      );
    });

    test('a chain without a known explorer gets no link, never a guess', () {
      expect(EvmExplorer.supports('tempo'), isFalse);
      expect(EvmExplorer.txUrl('tempo', _hash), isNull);
      expect(EvmExplorer.addressUrl('tempo', _address), isNull);
      expect(EvmExplorer.txUrl('not-a-chain', _hash), isNull);
    });

    test('a malformed hash or address gets no link', () {
      expect(EvmExplorer.txUrl('eth', ''), isNull);
      expect(EvmExplorer.txUrl('eth', '0x1234'), isNull);
      // 40 hex characters is an address, not a transaction hash.
      expect(EvmExplorer.txUrl('eth', _address), isNull);
      expect(EvmExplorer.addressUrl('eth', _hash), isNull);
      expect(EvmExplorer.addressUrl('eth', '0xzz${'0' * 38}'), isNull);
    });

    test('every listed explorer is a real chain in the registry', () {
      for (final key in EvmExplorer.bases.keys) {
        expect(
          kChainByKey[key],
          isNotNull,
          reason: '$key has an explorer but is not in chains.yaml',
        );
      }
    });
  });
}
