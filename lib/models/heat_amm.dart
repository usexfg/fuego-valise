/// Models for the Hearth AMM / orderbook subsystem.
///
/// Field names and types match the fuego-suite C++ response structs exactly.
/// See: CoreRpcServerCommandsDefinitions.h lines 2448-2497 (HeatMetrics),
///      CoreRpcServerCommandsDefinitions.h lines 1613-1653 (PoolInfo),
///      CoreRpcServerCommandsDefinitions.h lines 1047-1087 (OrderBookState),
///      CoreRpcServerCommandsDefinitions.h lines 2500+ (AmmQuote).

import '../core/constants.dart';
import 'portfolio.dart' show groupThousands;

/// Response to `/get_heat_metrics`
/// C++: COMMAND_RPC_GET_HEAT_METRICS (CoreRpcServerCommandsDefinitions.h:2448-2497)
class HeatMetrics {
  final int heatSupply;
  final int heatOnDeposit;
  final int burnedXfg;
  final int totalBurnedXfg;
  final int redemptionPriceNum;
  final int redemptionPriceDenom;
  final int redemptionRateNum;
  final int redemptionRateDenom;
  final int treasuryBalance;
  final int treasuryCounterXfg;
  final int swfBurnedXfgPendingHeat;
  final int swfHeatBalance;
  final int epochSwapFees;
  final int vaultHeatCdFeePool;
  final int vaultHeatLpReserve;
  final int vaultHeatGeneral;
  final int vaultHeatSwf;
  final int vaultXfgCdFeePool;
  final int vaultXfgLpReserve;
  final int vaultXfgGeneral;
  final String status;

  const HeatMetrics({
    required this.heatSupply,
    required this.heatOnDeposit,
    required this.burnedXfg,
    required this.totalBurnedXfg,
    required this.redemptionPriceNum,
    required this.redemptionPriceDenom,
    required this.redemptionRateNum,
    required this.redemptionRateDenom,
    required this.treasuryBalance,
    required this.treasuryCounterXfg,
    required this.swfBurnedXfgPendingHeat,
    required this.swfHeatBalance,
    required this.epochSwapFees,
    required this.vaultHeatCdFeePool,
    required this.vaultHeatLpReserve,
    required this.vaultHeatGeneral,
    required this.vaultHeatSwf,
    required this.vaultXfgCdFeePool,
    required this.vaultXfgLpReserve,
    required this.vaultXfgGeneral,
    required this.status,
  });

  /// Nodes before the v11 package report the older name of a renamed field.
  factory HeatMetrics.fromJson(Map<String, dynamic> json) {
    return HeatMetrics(
      heatSupply: _u64(json['heat_supply']),
      heatOnDeposit: _u64(json['heat_on_deposit']),
      burnedXfg: _u64(json['burned_xfg']),
      totalBurnedXfg: _u64(json['total_burned_xfg']),
      redemptionPriceNum: _u64(json['redemption_price_num']),
      redemptionPriceDenom: _u64(json['redemption_price_denom']),
      redemptionRateNum: _u64(json['redemption_rate_num']),
      redemptionRateDenom: _u64(json['redemption_rate_denom']),
      treasuryBalance: _u64(
        json['auntpol_balance'] ?? json['treasury_balance'],
      ),
      treasuryCounterXfg: _u64(
        json['auntpol_hearth_counter_xfg'] ?? json['treasury_counter_xfg'],
      ),
      swfBurnedXfgPendingHeat: _u64(
        json['pwr_burned_xfg_pending_heat'] ??
            json['swf_burned_xfg_pending_heat'],
      ),
      swfHeatBalance: _u64(json['swf_heat_balance']),
      epochSwapFees: _u64(
        json['epoch_auntpol_fees'] ?? json['epoch_swap_fees'],
      ),
      vaultHeatCdFeePool: _u64(json['vault_heat_cd_fee_pool']),
      vaultHeatLpReserve: _u64(json['vault_heat_lp_reserve']),
      vaultHeatGeneral: _u64(json['vault_heat_general']),
      vaultHeatSwf: _u64(json['vault_heat_pwr'] ?? json['vault_heat_swf']),
      vaultXfgCdFeePool: _u64(json['vault_xfg_cd_fee_pool']),
      vaultXfgLpReserve: _u64(json['vault_xfg_lp_reserve']),
      vaultXfgGeneral: _u64(json['vault_xfg_general']),
      status: json['status'] as String? ?? '',
    );
  }

  /// Redemption price as a human-readable double (num/denom).
  double get redemptionPriceValue => redemptionPriceDenom != 0
      ? redemptionPriceNum / redemptionPriceDenom
      : 0.0;

  /// Redemption price as a display string (num/denom).
  String get redemptionPrice => redemptionPriceValue.toStringAsFixed(6);

  /// Redemption rate as a human-readable double.
  double get redemptionRate =>
      redemptionRateDenom != 0 ? redemptionRateNum / redemptionRateDenom : 0.0;

  /// Price per XFG in HEAT (num/denom).
  /// When denom == 0, price is undefined.
  String get formattedRedemptionPrice {
    if (redemptionPriceDenom == 0) return '—';
    return '${(redemptionPriceNum / redemptionPriceDenom).toStringAsFixed(6)} HEAT/XFG';
  }

  /// CD yield (APY) as a percent double. C++ does not populate
  /// redemption_rate_* yet, so this is 0 until the daemon fills it.
  double get currentApy => redemptionRate * 100;

  /// HEAT in circulation (atomic units) as a display string.
  String get supply => heatSupply.toString();

  /// Treasury balance (atomic units) as a display string.
  String get treasury => treasuryBalance.toString();

  /// CD yield as a display string.
  String get cdYield => '${currentApy.toStringAsFixed(2)}%';

  /// XFG LP reserve (atomic units) as a display string.
  String get poolXfg => vaultXfgLpReserve.toString();

  /// HEAT LP reserve (atomic units) as a display string.
  String get poolHeat => vaultHeatLpReserve.toString();

  /// De-facto mint target: the current redemption price.
  String get piTarget => formattedRedemptionPrice;
}

/// Single level in the orderbook.
/// C++: COMMAND_RPC_GET_ORDER_BOOK::response::OrderBookLevelJson
/// (CoreRpcServerCommandsDefinitions.h:1047-1087)
/// price/amount are uint64_t (JSON numbers, atomic units).
class OrderBookLevel {
  final String price;
  final String amount;
  final int orderCount;

  const OrderBookLevel({
    required this.price,
    required this.amount,
    required this.orderCount,
  });

  factory OrderBookLevel.fromJson(Map<String, dynamic> json) {
    return OrderBookLevel(
      price: json['price']?.toString() ?? '0',
      amount: json['amount']?.toString() ?? '0',
      orderCount: json['orderCount'] as int? ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
    'price': price,
    'amount': amount,
    'orderCount': orderCount,
  };
}

/// Response to `/getorderbook`
/// C++: COMMAND_RPC_GET_ORDER_BOOK (CoreRpcServerCommandsDefinitions.h:1047-1087)
class OrderBookState {
  final List<OrderBookLevel> bids;
  final List<OrderBookLevel> asks;
  final String spread;
  final int height;
  final String status;

  const OrderBookState({
    required this.bids,
    required this.asks,
    required this.spread,
    required this.height,
    required this.status,
  });

  factory OrderBookState.fromJson(Map<String, dynamic> json) {
    final bidsRaw = json['bids'] as List<dynamic>? ?? [];
    final asksRaw = json['asks'] as List<dynamic>? ?? [];
    return OrderBookState(
      bids: bidsRaw
          .map((e) => OrderBookLevel.fromJson(e as Map<String, dynamic>))
          .toList(),
      asks: asksRaw
          .map((e) => OrderBookLevel.fromJson(e as Map<String, dynamic>))
          .toList(),
      spread: json['spread']?.toString() ?? '0',
      height: _u64(json['height']),
      status: json['status'] as String? ?? '',
    );
  }

  /// Best bid price (highest bid).
  OrderBookLevel? get bestBid => bids.isNotEmpty ? bids.first : null;

  /// Best ask price (lowest ask).
  OrderBookLevel? get bestAsk => asks.isNotEmpty ? asks.first : null;
}

/// Response to `/amm_quote`
/// C++: COMMAND_RPC_AMM_QUOTE (CoreRpcServerCommandsDefinitions.h:2500+)
class AmmQuote {
  final String expectedOutput;
  final String priceImpactBps;
  final String fee;
  final String status;

  const AmmQuote({
    required this.expectedOutput,
    required this.priceImpactBps,
    required this.fee,
    required this.status,
  });

  factory AmmQuote.fromJson(Map<String, dynamic> json) {
    return AmmQuote(
      expectedOutput: json['expected_output']?.toString() ?? '0',
      priceImpactBps: json['price_impact_bps']?.toString() ?? '0',
      fee: json['fee']?.toString() ?? '0',
      status: json['status'] as String? ?? '',
    );
  }

  /// Output amount (atomic units) as a display string.
  String get outputAmount => expectedOutput;

  /// Price impact in basis points (1/100th of a percent).
  String get priceImpact => priceImpactBps;
}

/// Response to `/amm_pool_info`
/// C++: COMMAND_RPC_AMM_POOL_INFO (CoreRpcServerCommandsDefinitions.h:1613-1653)
class PoolInfo {
  final int reserveXfg;
  final int reserveHeat;
  final int totalLpShares;
  final int spotPrice;
  final int epochSwapFees;
  final int hearthTwap;
  final String status;

  const PoolInfo({
    required this.reserveXfg,
    required this.reserveHeat,
    required this.totalLpShares,
    required this.spotPrice,
    required this.epochSwapFees,
    required this.hearthTwap,
    required this.status,
  });

  factory PoolInfo.fromJson(Map<String, dynamic> json) {
    return PoolInfo(
      reserveXfg: _u64(json['reserve_xfg']),
      reserveHeat: _u64(json['reserve_heat']),
      totalLpShares: _u64(json['total_lp_shares']),
      spotPrice: _u64(json['spot_price']),
      epochSwapFees: _u64(
        json['epoch_auntpol_fees'] ?? json['epoch_swap_fees'],
      ),
      hearthTwap: _u64(json['hearth_twap']),
      status: json['status'] as String? ?? '',
    );
  }

  /// HEAT per XFG in whole coins. Null until the pool has a price.
  double? get heatPerXfg => spotPrice > 0 ? spotPrice / atomicPerCoin : null;

  /// XFG reserve in whole coins as a display string.
  String get xfgBalance => wholeCoins(reserveXfg);

  /// HEAT reserve in whole coins as a display string.
  String get heatBalance => wholeCoins(reserveHeat);

  /// Total LP shares as a display string.
  String get heatTotalSupply => totalLpShares.toString();

  /// Total liquidity value in HEAT units.
  String get totalLiquidity => totalLpShares.toString();
}

/// Atomic units as whole coins, two decimals.
String wholeCoins(int atomic) =>
    groupThousands((atomic / atomicPerCoin).toStringAsFixed(2));

int _u64(Object? value) {
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? 0;
}
