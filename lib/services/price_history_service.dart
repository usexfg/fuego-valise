import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import '../core/constants.dart';
import '../models/candlestick.dart';

class PriceHistoryService {
  static final PriceHistoryService _instance = PriceHistoryService._();
  factory PriceHistoryService() => _instance;
  PriceHistoryService._();

  /// XFG/USD candles for every chart that shows them. Null until loaded.
  final ValueNotifier<List<Candlestick>?> history = ValueNotifier(null);

  late final Future<void> _asset = _readAsset();
  int? _launchTime;

  /// Unix time of the ΗΞΔŦ launch block, once a node has reported it.
  int? get launchTime => _launchTime;

  /// Synthetic flat series at [xfgLaunchUsd] ending today. For surfaces that
  /// must render something instead of "no history".
  List<Candlestick> launchSeries({int count = 60}) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return List<Candlestick>.generate(
      count,
      (i) => Candlestick(
        time: now - (count - 1 - i) * 86400,
        open: xfgLaunchUsd,
        high: xfgLaunchUsd,
        low: xfgLaunchUsd,
        close: xfgLaunchUsd,
      ),
    );
  }

  Future<List<Candlestick>> loadAll() async {
    await _asset;
    return history.value!;
  }

  Future<void> _readAsset() async {
    final jsonStr = await rootBundle.loadString(
      'assets/data/xfg_historical_prices.json',
    );
    final List<dynamic> raw = jsonDecode(jsonStr) as List<dynamic>;
    history.value = raw
        .map((e) => Candlestick.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// Ends the history with the ΗΞΔŦ launch candle, dated at its block. Does
  /// nothing while that block is unmined or no node can date it.
  Future<void> markLaunch(
    Future<int> Function(int height) blockTimestamp,
  ) async {
    final traded = await loadAll();
    if (_launchTime != null) return;
    final int minedAt;
    try {
      minedAt = await blockTimestamp(heatLaunchHeight);
    } on Object {
      return;
    }
    if (!_canFollow(traded, minedAt)) return;
    _launchTime = minedAt;
    history.value = [
      ...traded,
      Candlestick(
        time: minedAt,
        open: xfgLaunchUsd,
        high: xfgLaunchUsd,
        low: xfgLaunchUsd,
        close: xfgLaunchUsd,
      ),
    ];
  }

  /// Block times come from whichever node the wallet is on, so one that would
  /// reorder the history or sit in the future is refused.
  static bool _canFollow(List<Candlestick> traded, int minedAt) {
    const allowedClockSkew = 2 * 3600;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final afterHistory = traded.isEmpty || minedAt > traded.last.time;
    return afterHistory && minedAt <= now + allowedClockSkew;
  }

  List<Candlestick> aggregateDaily(List<Candlestick> daily) {
    return daily;
  }

  double get currentPrice {
    final candles = history.value;
    if (candles == null || candles.isEmpty) return 0;
    return candles.last.close;
  }

  double? priceAt(int timestamp) {
    final candles = history.value;
    if (candles == null) return null;
    for (int i = candles.length - 1; i >= 0; i--) {
      if (candles[i].time <= timestamp) return candles[i].close;
    }
    return null;
  }
}
