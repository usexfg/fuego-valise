import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/evm_fee_presets.dart';

/// 1 gwei.
final _gwei = BigInt.from(1000000000);

void main() {
  group('EvmFeePresets.eip1559', () {
    test(
      'normal is 2 x base fee + the full tip, the signer\'s old formula',
      () {
        final presets = EvmFeePresets.eip1559(
          baseFee: BigInt.from(20) * _gwei,
          priorityFee: _gwei,
        );
        expect(
          presets.normal.maxFeePerGas,
          BigInt.from(20) * _gwei * BigInt.two + _gwei,
        );
        expect(presets.normal.maxPriorityFeePerGas, _gwei);
        expect(presets.normal.isLegacy, isFalse);
        expect(presets.isLegacy, isFalse);
      },
    );

    test('tiers are ordered slow < normal < fast', () {
      final presets = EvmFeePresets.eip1559(
        baseFee: BigInt.from(20) * _gwei,
        priorityFee: _gwei,
      );
      expect(presets.slow.maxFeePerGas, lessThan(presets.normal.maxFeePerGas));
      expect(presets.normal.maxFeePerGas, lessThan(presets.fast.maxFeePerGas));
      expect(
        presets.slow.maxPriorityFeePerGas,
        lessThan(presets.fast.maxPriorityFeePerGas),
      );
      expect(presets.forSpeed(EvmFeeSpeed.fast), same(presets.fast));
      expect(presets.quotes, hasLength(3));
    });

    test('every tier can pay the base fee and the tip out of its max fee', () {
      // A tiny base fee with a large tip is the case that breaks naive
      // percentage maths: 110% of 1 wei is 1 wei, which cannot also pay a
      // 10-wei tip.
      for (final base in [
        BigInt.one,
        BigInt.from(1000),
        BigInt.from(20) * _gwei,
      ]) {
        for (final tip in [BigInt.zero, BigInt.one, _gwei * BigInt.from(50)]) {
          final presets = EvmFeePresets.eip1559(
            baseFee: base,
            priorityFee: tip,
          );
          for (final quote in presets.quotes) {
            expect(
              quote.maxFeePerGas,
              greaterThanOrEqualTo(base + tip),
              reason: 'base $base tip $tip tier ${quote.speed.name}',
            );
            // The tip a tier offers never exceeds the max fee it sets.
            expect(
              quote.maxPriorityFeePerGas,
              lessThanOrEqualTo(quote.maxFeePerGas),
            );
          }
        }
      }
    });

    test('a zero tip keeps the max fee at or above the base fee', () {
      final presets = EvmFeePresets.eip1559(
        baseFee: BigInt.from(100),
        priorityFee: BigInt.zero,
      );
      expect(presets.slow.maxFeePerGas, greaterThanOrEqualTo(BigInt.from(100)));
      expect(presets.fast.maxPriorityFeePerGas, BigInt.zero);
    });

    test('worst-case cost scales with the gas limit', () {
      final presets = EvmFeePresets.eip1559(
        baseFee: BigInt.from(20) * _gwei,
        priorityFee: _gwei,
      );
      final gas = BigInt.from(21000);
      expect(presets.normal.costForGas(gas), gas * presets.normal.maxFeePerGas);
      expect(
        presets.fast.costForGas(gas),
        greaterThan(presets.normal.costForGas(gas)),
      );
    });
  });

  group('EvmFeePresets.legacy', () {
    test(
      'each tier is one gas price, with no separate tip to double count',
      () {
        final presets = EvmFeePresets.legacy(gasPrice: BigInt.from(10) * _gwei);
        expect(presets.isLegacy, isTrue);
        for (final quote in presets.quotes) {
          expect(quote.isLegacy, isTrue);
          expect(quote.gasPrice, isNotNull);
          expect(quote.effectiveGasPrice, quote.gasPrice);
          expect(quote.maxPriorityFeePerGas, quote.gasPrice);
        }
        // Normal pays the quote unchanged.
        expect(presets.normal.gasPrice, BigInt.from(10) * _gwei);
        expect(presets.slow.gasPrice, lessThan(presets.normal.gasPrice!));
        expect(presets.fast.gasPrice, greaterThan(presets.normal.gasPrice!));
        expect(
          presets.normal.costForGas(BigInt.from(21000)),
          BigInt.from(21000) * BigInt.from(10) * _gwei,
        );
      },
    );
  });
}
