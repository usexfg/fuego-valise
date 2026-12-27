import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/bloc/hearth/hearth_cubit.dart';
import 'package:fuego/models/heat_amm.dart';
import 'package:fuego/models/hearth_orders.dart';
import 'package:fuego/services/fuego_daemon_client.dart';

class _PoolOnlyDaemon extends FuegoDaemonClient {
  @override
  Future<PoolInfo> getPoolInfo() async =>
      PoolInfo.fromJson(const {'spot_price': 1250000});

  @override
  Future<double?> getHeatUsd() async => throw DaemonException('no price');

  @override
  Future<OrderBookState> getOrderbookState() async =>
      throw DaemonException('404');

  @override
  Future<int> getNetworkHeight() async => throw DaemonException('down');

  @override
  Future<List<MyLimitOrder>> getMyLimitOrders() async =>
      throw DaemonException('locked');

  @override
  Future<List<UnminedTransaction>> getUnminedTransactions() async =>
      throw DaemonException('locked');
}

class _PricedDaemon extends _PoolOnlyDaemon {
  @override
  Future<double?> getHeatUsd() async => 1.58;
}

void main() {
  test('a failed order book or HEAT value still shows the pool', () async {
    final cubit = HearthCubit(_PoolOnlyDaemon());
    await cubit.loadPool();
    expect(cubit.state.isLoading, isFalse);
    expect(cubit.state.pool!.heatPerXfg, 0.125);
    expect(cubit.state.heatUsd, isNull);
    expect(cubit.state.orderBookState, isNull);
    await cubit.close();
  });

  test('the HEAT value reaches the state', () async {
    final cubit = HearthCubit(_PricedDaemon());
    await cubit.loadPool();
    expect(cubit.state.heatUsd, 1.58);
    await cubit.close();
  });
}
