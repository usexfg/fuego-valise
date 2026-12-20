import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/network_catalog.g.dart';
import 'package:fuego/models/swap_models.dart';

void main() {
  test('ready set matches the single SwapPairSdk enum', () {
    expect(
      kReadyNetworks.map((row) => row.swapPairId).toList(),
      SwapPairSdk.values.map((pair) => pair.id).toList(),
    );
    expect(
      kReadyNetworks.map((row) => row.ticker).toList(),
      SwapPairSdk.values.map((pair) => pair.ticker).toList(),
    );
    expect(kReadyNetworks, hasLength(39));
  });

  test(
    'every pin id is in the catalog once, and DOGE/DASH/ZEC are not ready',
    () {
      final ids = kNetworkCatalog
          .map((row) => row.swapPairId)
          .whereType<int>()
          .toList();
      expect(ids.toSet(), hasLength(ids.length));
      expect(ids, containsAll(List<int>.generate(46, (i) => i)));
      expect(SwapPairSdk.tryFromId(17), isNull);
      expect(SwapPairSdk.tryFromId(22), isNull);
      expect(() => SwapPairSdk.fromId(46), throwsFormatException);
      expect(SwapPairSdk.fromId(1), SwapPairSdk.eth);

      for (final id in [20, 21, 22]) {
        final row = networkBySwapPairId(id)!;
        expect(row.activation, 'needs_wallet_wiring');
        expect(row.suiteStatus, 'registers');
        expect(row.enumName, isNull);
        expect(row.note, contains('Suite gates'));
        expect(kReadyNetworks.any((r) => r.swapPairId == id), isFalse);
      }
      expect(networkBySwapPairId(20)!.wireName, 'DOGE');
      expect(networkBySwapPairId(21)!.wireName, 'DASH');
      expect(networkBySwapPairId(22)!.wireName, 'ZCASH');
    },
  );

  test('staged rows cannot be ready, and SIA divisor is recorded', () {
    final sia = networkBySwapPairId(17);
    expect(sia, isNotNull);
    expect(sia!.activation, 'staged_in_suite');
    expect(sia.suiteStatus, 'staged');
    expect(sia.ctrDivisor, '1e24');
    expect(sia.cppAcceptsTicker, isTrue);

    for (final row in kNetworkCatalog) {
      if (row.suiteStatus == 'staged') {
        expect(row.activation, isNot('ready'));
      }
      if (row.activation == 'ready') {
        expect(row.suiteStatus, 'registers');
        expect(row.enumName, isNotNull);
      }
    }
  });

  test('display tickers the C++ parser rejects stay off the wire', () {
    final rejected = kNetworkCatalog
        .where((row) => row.swapPairId != null && !row.cppAcceptsTicker)
        .map((row) => row.ticker)
        .toSet();
    expect(rejected, containsAll({'RHC', 'MON'}));
    expect(networkBySwapPairId(11)!.wireName, 'POLYGON');
    expect(networkBySwapPairId(11)!.ticker, 'POLY');
    expect(networkBySwapPairId(11)!.cppAcceptsTicker, isTrue);
  });

  test('wallet-only rows have no swap pair id', () {
    final wallet = kNetworkCatalog.where(
      (row) => row.activation == 'wallet_only',
    );
    expect(wallet.map((row) => row.key).toSet(), {'tempo'});
    for (final row in wallet) {
      expect(row.swapPairId, isNull);
    }
  });
}
