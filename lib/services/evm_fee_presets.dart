/// Slow / normal / fast fee choices for one EVM transaction.
///
/// The signer used to work out `maxFeePerGas = 2 × baseFee + tip` inline; this
/// is the same arithmetic in one place, with the two faster and slower tiers
/// derived from the same numbers so the UI cannot quote a fee the signer would
/// never produce.
///
/// Every EIP-1559 tier keeps `maxFeePerGas >= baseFee + tip`. A max fee below
/// that is not payable: the miner's tip has to come out of the same number, so
/// a "cheap" tier that undercuts the base fee would be rejected outright
/// instead of just mining slowly.
class EvmFeePresets {
  EvmFeePresets._({
    required this.slow,
    required this.normal,
    required this.fast,
    required this.baseFee,
    required this.priorityFee,
  });

  final EvmFeeQuote slow;
  final EvmFeeQuote normal;
  final EvmFeeQuote fast;

  /// The block base fee the tiers were derived from. Zero for a pre-1559 chain.
  final BigInt baseFee;

  /// The priority fee (miner tip) the tiers were derived from. For a legacy
  /// chain this is the gas price the node quoted.
  final BigInt priorityFee;

  bool get isLegacy => normal.isLegacy;

  EvmFeeQuote forSpeed(EvmFeeSpeed speed) => switch (speed) {
    EvmFeeSpeed.slow => slow,
    EvmFeeSpeed.normal => normal,
    EvmFeeSpeed.fast => fast,
  };

  List<EvmFeeQuote> get quotes => [slow, normal, fast];

  /// Share of the base fee each tier is willing to pay, in percent.
  static const Map<EvmFeeSpeed, int> maxFeePercentOfBase = {
    EvmFeeSpeed.slow: 110,
    EvmFeeSpeed.normal: 200,
    EvmFeeSpeed.fast: 250,
  };

  /// Share of the suggested tip each tier offers, in percent.
  static const Map<EvmFeeSpeed, int> tipPercent = {
    EvmFeeSpeed.slow: 80,
    EvmFeeSpeed.normal: 100,
    EvmFeeSpeed.fast: 150,
  };

  /// Share of the quoted gas price each legacy tier pays, in percent.
  static const Map<EvmFeeSpeed, int> legacyPercent = {
    EvmFeeSpeed.slow: 90,
    EvmFeeSpeed.normal: 100,
    EvmFeeSpeed.fast: 115,
  };

  /// Tiers for an EIP-1559 block. `normal` is `2 × baseFee + tip`, the value
  /// the signer fills when no preset is chosen.
  factory EvmFeePresets.eip1559({
    required BigInt baseFee,
    required BigInt priorityFee,
  }) {
    EvmFeeQuote tier(EvmFeeSpeed speed) {
      final tip = _percent(priorityFee, tipPercent[speed]!);
      final computed = _percent(baseFee, maxFeePercentOfBase[speed]!) + tip;
      // The floor: a max fee below base + tip cannot pay both.
      final floor = baseFee + priorityFee;
      return EvmFeeQuote(
        speed: speed,
        maxFeePerGas: computed < floor ? floor : computed,
        maxPriorityFeePerGas: tip,
      );
    }

    return EvmFeePresets._(
      slow: tier(EvmFeeSpeed.slow),
      normal: tier(EvmFeeSpeed.normal),
      fast: tier(EvmFeeSpeed.fast),
      baseFee: baseFee,
      priorityFee: priorityFee,
    );
  }

  /// Tiers for a chain without EIP-1559 support: one gas price per tier.
  factory EvmFeePresets.legacy({required BigInt gasPrice}) {
    EvmFeeQuote tier(EvmFeeSpeed speed) {
      final price = _percent(gasPrice, legacyPercent[speed]!);
      return EvmFeeQuote(
        speed: speed,
        maxFeePerGas: price,
        // A legacy transaction has no tip field of its own; the price carries
        // both, so reporting a separate tip would double-count it.
        maxPriorityFeePerGas: price,
        gasPrice: price,
      );
    }

    return EvmFeePresets._(
      slow: tier(EvmFeeSpeed.slow),
      normal: tier(EvmFeeSpeed.normal),
      fast: tier(EvmFeeSpeed.fast),
      baseFee: BigInt.zero,
      priorityFee: gasPrice,
    );
  }

  static BigInt _percent(BigInt value, int percent) =>
      value * BigInt.from(percent) ~/ BigInt.from(100);
}

enum EvmFeeSpeed { slow, normal, fast }

/// One fee tier, in wei per gas.
class EvmFeeQuote {
  const EvmFeeQuote({
    required this.speed,
    required this.maxFeePerGas,
    required this.maxPriorityFeePerGas,
    this.gasPrice,
  });

  final EvmFeeSpeed speed;

  /// Ceiling the sender pays per gas unit. Equals [gasPrice] on a legacy chain.
  final BigInt maxFeePerGas;

  /// Miner tip per gas unit. Equals [gasPrice] on a legacy chain, which has no
  /// separate tip field.
  final BigInt maxPriorityFeePerGas;

  /// Set only on a pre-1559 chain, where the transaction carries one price.
  final BigInt? gasPrice;

  bool get isLegacy => gasPrice != null;

  /// What a gas unit costs at most, whichever pricing model the chain uses.
  BigInt get effectiveGasPrice => gasPrice ?? maxFeePerGas;

  /// Worst-case cost of [gasLimit] units at this tier, in wei.
  BigInt costForGas(BigInt gasLimit) => gasLimit * effectiveGasPrice;

  @override
  String toString() =>
      '${speed.name}: ${effectiveGasPrice}wei/gas'
      '${isLegacy ? ' (legacy)' : ', tip $maxPriorityFeePerGas'}';
}
