import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/swap_models.dart';
import 'package:fuego/services/swap_daemon_client.dart';

Map<String, dynamic> _daemonTrade({Object? pair = 9, String rate = '500000'}) =>
    {
      'pair': pair,
      'xfgAmount': 255000000,
      'ctrAmount': 5100,
      'ctrAmountAtomic': '5100',
      'rate': rate,
      'blockHeight': 0,
      'timestamp': 1790000000,
    };

void main() {
  test('reads the fields fuegod sends and quotes coin per XFG', () {
    final trade = SwapTradeSdk.fromJson(_daemonTrade());
    expect(trade.pair, SwapPairSdk.btc);
    expect(trade.xfgAmount, 255000000);
    expect(trade.counterpartyPerXfg, closeTo(0.000002, 1e-15));
    expect(trade.timestamp, 1790000000);
  });

  test('an unknown rate stays unknown', () {
    for (final rate in ['0.000000', 'nan', '']) {
      final trade = SwapTradeSdk.fromJson(_daemonTrade(rate: rate));
      expect(trade.counterpartyPerXfg, isNull);
    }
  });

  test('a pair this wallet does not know is refused', () {
    expect(
      () => SwapTradeSdk.fromJson(_daemonTrade(pair: 20)),
      throwsFormatException,
    );
  });

  test('a tiny rate keeps its digits and survives the trip to the wire', () {
    expect(formatCoinPerXfg(0.000001975), '0.00000197500');
    expect(formatCoinPerXfg(0.1975), '0.197500');
    expect(formatCoinPerXfg(1234.5), '1234.5000');
    for (final unknown in [0.0, -1.0, double.nan, double.infinity]) {
      expect(formatCoinPerXfg(unknown), '--');
    }
    const offerRateNum = 5063291139241;
    final offer = SwapOfferSdk.fromJson(const {
      'pair': 9,
      'offerId': 'o',
      'xfgAmount': 12345678,
      'rateNum': offerRateNum,
    });
    final refilled = SwapDaemonClient.counterpartyPerXfgToRateNum(
      formatCoinPerXfg(offer.rate),
    );
    expect((refilled - offerRateNum).abs() / offerRateNum, lessThan(1e-5));
  });
}
