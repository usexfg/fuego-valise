import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/core/constants.dart';
import 'package:fuego/models/heat_amm.dart';

PoolInfo _pool({int spotPrice = 1250000}) => PoolInfo.fromJson({
  'reserve_xfg': 8000 * atomicPerCoin,
  'reserve_heat': 1000 * atomicPerCoin,
  'spot_price': spotPrice,
});

void main() {
  test('the launch pool prices XFG at 0.125 HEAT, not raw atomics', () {
    expect(_pool().heatPerXfg, 0.125);
  });

  test('reserves read in whole coins', () {
    expect(_pool().xfgBalance, '8\u2009000.00');
    expect(_pool().heatBalance, '1\u2009000.00');
  });

  test('a pool without a spot price has no price', () {
    expect(_pool(spotPrice: 0).heatPerXfg, isNull);
  });

  test('the launch point is 8 XFG per HEAT at 1.58 dollars', () {
    expect(heatPerXfgAtLaunch, 0.125);
    expect(xfgLaunchUsd, closeTo(0.1975, 1e-12));
  });
}
