import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/evm_account_service.dart';
import 'package:fuego/services/evm_rpc_pool.dart';
import 'package:fuego/services/evm_signer.dart';
import 'package:web3dart/web3dart.dart';

const _key = '0000000000000000000000000000000000000000000000000000000000000001';
const _address = '0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf';

EvmAccount accountOf(EvmSignerKind kind) => EvmAccount(
  id: 'id-1',
  name: 'Main',
  chainKey: 'eth',
  address: _address,
  createdAt: 0,
  kind: kind,
);

class FakeBridge implements ExternalSignerBridge {
  @override
  String get label => 'WalletConnect';

  @override
  Future<List<String>> accounts() async => [_address];

  @override
  Future<String> sendTransaction({
    required int chainId,
    required Map<String, Object?> transaction,
  }) async => '0x${'a' * 64}';

  @override
  Future<void> disconnect() async {}
}

void main() {
  group('EvmAccount kind', () {
    test('round-trips through JSON', () {
      for (final kind in EvmSignerKind.values) {
        final decoded = EvmAccount.fromJson(accountOf(kind).toJson());
        expect(decoded.kind, kind);
        expect(decoded.address, _address);
      }
    });

    test('a registry written before kinds existed is local', () {
      final legacy = EvmAccount.fromJson({
        'id': 'old',
        'name': 'Imported',
        'chainKey': 'eth',
        'address': _address,
        'createdAt': 1,
      });
      expect(legacy.kind, EvmSignerKind.local);
    });
  });

  group('signerForAccount', () {
    test('local account with a key signs', () {
      final signer = EvmAccountService.signerForAccount(
        account: accountOf(EvmSignerKind.local),
        privateKey: _key,
      );
      expect(signer, isA<LocalEvmSigner>());
      expect(signer.address, _address);
    });

    test('local account with no key says so instead of signing', () {
      expect(
        () => EvmAccountService.signerForAccount(
          account: accountOf(EvmSignerKind.local),
        ),
        throwsA(isA<EvmSignerException>()),
      );
    });

    test('watch-only account cannot sign', () {
      final signer = EvmAccountService.signerForAccount(
        account: accountOf(EvmSignerKind.watchOnly),
      );
      expect(signer.canSign, isFalse);
      expect(
        () => signer.send(
          pool: EvmRpcPool('eth', const [], chainId: 1),
          chainId: 1,
          transaction: accountTransaction(),
        ),
        throwsA(isA<EvmSignerException>()),
      );
    });

    test('external account needs a connected bridge', () {
      expect(
        () => EvmAccountService.signerForAccount(
          account: accountOf(EvmSignerKind.external),
        ),
        throwsA(isA<EvmSignerException>()),
      );

      final signer = EvmAccountService.signerForAccount(
        account: accountOf(EvmSignerKind.external),
        bridge: FakeBridge(),
      );
      expect(signer, isA<ExternalEvmSigner>());
      expect(signer.canSign, isTrue);
    });
  });
}

Transaction accountTransaction() => Transaction(
  to: EthereumAddress.fromHex('0x2222222222222222222222222222222222222222'),
  nonce: 0,
  maxGas: 21000,
  maxPriorityFeePerGas: EtherAmount.inWei(BigInt.from(1)),
  maxFeePerGas: EtherAmount.inWei(BigInt.from(2)),
);
