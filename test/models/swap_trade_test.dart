import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/swap_models.dart';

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
}
