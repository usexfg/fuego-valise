import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/core/constants.dart';
import 'package:fuego/services/price_history_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = PriceHistoryService();

  test('the history alone carries no launch candle', () async {
    final history = await service.loadAll();
    expect(history.last.close, isNot(closeTo(xfgLaunchUsd, 1e-9)));
    expect(service.launchTime, isNull);
  });

  test('an unmined launch block adds nothing', () async {
    final before = (await service.loadAll()).length;
    await service.markLaunch((_) async => throw Exception('To big height'));
    expect((await service.loadAll()).length, before);
    expect(service.launchTime, isNull);
  });

  test('a block time before the history or in the future is refused', () async {
    final traded = await service.loadAll();
    final nextYear =
        DateTime.now().add(const Duration(days: 365)).millisecondsSinceEpoch ~/
        1000;
    for (final time in [traded.last.time, nextYear]) {
      await service.markLaunch((_) async => time);
      expect(service.launchTime, isNull);
      expect(await service.loadAll(), same(traded));
    }
  });

  test(
    'a retry after a failure adds one candle and tells the charts',
    () async {
      final before = await service.loadAll();
      final minedAt = before.last.time + 86400;
      final heights = <int>[];
      final published = <int>[];
      service.history.addListener(
        () => published.add(service.history.value!.length),
      );
      Future<int> reader(int height) async {
        heights.add(height);
        return minedAt;
      }

      await service.markLaunch((_) async => throw Exception('Core is busy'));
      await Future.wait([
        service.markLaunch(reader),
        service.markLaunch(reader),
      ]);
      await service.markLaunch(reader);

      final after = await service.loadAll();
      expect(heights, everyElement(heatLaunchHeight));
      expect(published, everyElement(before.length + 1));
      expect(published, isNotEmpty);
      expect(after.length, before.length + 1);
      expect(after.last.time, minedAt);
      expect(after.last.close, xfgLaunchUsd);
      expect(service.launchTime, minedAt);
    },
  );
}
