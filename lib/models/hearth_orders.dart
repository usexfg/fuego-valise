import '../utils/hearth_amount.dart';
import 'hearth_estimate.dart';
import 'heat_amm.dart';

int _required(Map<String, dynamic> json, String field) {
  final value = json[field];
  if (value is! int) throw FormatException('reply has no $field');
  return value;
}

/// A quote together with the trade it was asked for.
class HearthQuote {
  final bool sellXfg;
  final int input;
  final HearthEstimate checked;
  final int fee;
  final int priceImpactBps;
  final DateTime fetchedAt;

  static const lifetime = Duration(seconds: 30);

  const HearthQuote({
    required this.sellXfg,
    required this.input,
    required this.checked,
    required this.fee,
    required this.priceImpactBps,
    required this.fetchedAt,
  });

  factory HearthQuote.fromReply(
    Map<String, dynamic> json, {
    required bool sellXfg,
    required int input,
    required HearthEstimate checked,
    required DateTime fetchedAt,
  }) => HearthQuote(
    sellXfg: sellXfg,
    input: input,
    checked: checked,
    fee: _required(json, 'fee'),
    priceImpactBps: _required(json, 'price_impact_bps'),
    fetchedAt: fetchedAt,
  );

  int get output => checked.amount;
  int get minOutput => lessSlippage(output);
}

/// One of this wallet's limit orders, as walletd reports it.
class MyLimitOrder {
  final String orderId;
  final bool isSell;
  final int amount;
  final int proceedsXfg;
  final int proceedsHeat;
  final int targetPrice;
  final int expiration;
  final bool resting;

  const MyLimitOrder({
    required this.orderId,
    required this.isSell,
    required this.amount,
    required this.proceedsXfg,
    required this.proceedsHeat,
    required this.targetPrice,
    required this.expiration,
    required this.resting,
  });

  factory MyLimitOrder.fromJson(Map<String, dynamic> json) => MyLimitOrder(
    orderId: json['order_id'] as String,
    isSell: json['side'] == 'sell',
    amount: _required(json, 'amount'),
    proceedsXfg: _required(json, 'proceeds_xfg'),
    proceedsHeat: _required(json, 'proceeds_heat'),
    targetPrice: _required(json, 'target_price'),
    expiration: _required(json, 'expiration'),
    resting: json['resting'] as bool,
  );

  /// XFG and HEAT a withdrawal would return now.
  int get payoutXfg => isSell ? amount : proceedsXfg;
  int get payoutHeat => isSell ? proceedsHeat : amount;
  bool get canWithdraw => payoutXfg > 0 || payoutHeat > 0;
}

/// A sent transaction no block has taken. Its inputs stay locked in walletd.
class UnminedTransaction {
  final String txHash;
  final int releasableInSecs;

  const UnminedTransaction({
    required this.txHash,
    required this.releasableInSecs,
  });

  factory UnminedTransaction.fromJson(Map<String, dynamic> json) =>
      UnminedTransaction(
        txHash: json['tx_hash'] as String,
        releasableInSecs: _required(json, 'releasable_in_secs'),
      );

  bool get releasable => releasableInSecs == 0;
}

/// Price levels of the resting orders in a `/get_limit_orders` reply. A buy
/// order escrows HEAT, so its XFG size is that HEAT at its price.
OrderBookState orderBookFromReply(Map<String, dynamic> json) {
  final orders = json['orders'];
  if (orders is! List) throw const FormatException('reply has no orders');
  final sizes = {true: <int, int>{}, false: <int, int>{}};
  final counts = {true: <int, int>{}, false: <int, int>{}};
  for (final order in orders.cast<Map<String, dynamic>>()) {
    if (order['withdrawn'] == true) continue;
    final isAsk = _required(order, 'side') == 1;
    final price = _required(order, 'target_price');
    final amount = _required(order, 'amount');
    if (price <= 0 || amount <= 0) continue;
    final xfg = isAsk ? amount : mulDiv(amount, 10000000, price);
    sizes[isAsk]!.update(price, (v) => v + xfg, ifAbsent: () => xfg);
    counts[isAsk]!.update(price, (v) => v + 1, ifAbsent: () => 1);
  }
  List<OrderBookLevel> levels(bool isAsk) {
    final prices = sizes[isAsk]!.keys.toList()..sort();
    return [
      for (final price in isAsk ? prices : prices.reversed)
        OrderBookLevel(
          price: '$price',
          amount: '${sizes[isAsk]![price]}',
          orderCount: counts[isAsk]![price]!,
        ),
    ];
  }

  return OrderBookState(
    bids: levels(false),
    asks: levels(true),
    spread: '0',
    height: 0,
    status: json['status'] as String? ?? '',
  );
}
