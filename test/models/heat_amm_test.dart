import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/models/heat_amm.dart';

const _renamed = {
  'treasury_balance': 'auntpol_balance',
  'treasury_counter_xfg': 'auntpol_hearth_counter_xfg',
  'swf_burned_xfg_pending_heat': 'pwr_burned_xfg_pending_heat',
  'epoch_swap_fees': 'epoch_auntpol_fees',
  'vault_heat_swf': 'vault_heat_pwr',
};

List<int> _read(Iterable<String> fields) {
  final reply = {for (final (n, field) in fields.indexed) field: n + 1};
  final metrics = HeatMetrics.fromJson(reply);
  expect(PoolInfo.fromJson(reply).epochSwapFees, metrics.epochSwapFees);
  return [
    metrics.treasuryBalance,
    metrics.treasuryCounterXfg,
    metrics.swfBurnedXfgPendingHeat,
    metrics.epochSwapFees,
    metrics.vaultHeatSwf,
  ];
}

void main() {
  test('renamed node fields are read under either name', () {
    expect(_read(_renamed.keys), [1, 2, 3, 4, 5]);
    expect(_read(_renamed.values), [1, 2, 3, 4, 5]);
  });
}
