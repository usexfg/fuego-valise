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

    test('chains whose explorer could not be verified get no link', () {
      // Dropped on purpose: scan.pulsechain.com is a link directory,
      // Moonscan stopped serving Moonriver data in August 2026, and peaq
      // documents Subscan only. A hidden link beats a broken one.
      for (final key in ['pls', 'moonriver', 'peaq', 'rh', 'doma', 'beam']) {
        expect(EvmExplorer.supports(key), isFalse, reason: key);
        expect(EvmExplorer.txUrl(key, _hash), isNull, reason: key);
      }
    });

    test('replaced explorers point at the host the chain documents', () {
      // Cronoscan was deprecated in October 2025, Plasma never used
      // explorer.plasma.to, and Seitrace is archived.
      expect(
        EvmExplorer.txUrl('cro', _hash),
        startsWith('https://explorer.cronos.com/tx/'),
      );
      expect(
        EvmExplorer.txUrl('monad', _hash),
        startsWith('https://monadscan.com/tx/'),
      );
      expect(
        EvmExplorer.txUrl('xpl', _hash),
        startsWith('https://plasmascan.to/tx/'),
      );
      expect(
        EvmExplorer.txUrl('sei', _hash),
        startsWith('https://seiscan.io/tx/'),
      );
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
