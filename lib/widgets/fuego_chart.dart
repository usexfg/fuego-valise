import 'package:flutter/material.dart';
import '../models/candlestick.dart';
import '../utils/trading_tokens.dart';
import 'maison_candle_chart.dart';

class FuegoChart extends StatelessWidget {
  final List<Candlestick> candles;
  final String pair;
  final Color? lineColor;
  final Color? bgColor;

  const FuegoChart({
    super.key,
    required this.candles,
    this.pair = '',
    this.lineColor,
    this.bgColor,
  });

  @override
  Widget build(BuildContext context) {
    if (candles.isEmpty) return const SizedBox.shrink();
    final bg = bgColor ?? TradingTokens.surfaceBase;
    final up = lineColor ?? TradingTokens.positive;
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        final width = constraints.maxWidth;
        if (height <= 0 || width <= 0) return const SizedBox.shrink();
        return Container(
          height: height,
          width: width,
          color: bg,
          clipBehavior: Clip.hardEdge,
          child: Stack(
            children: [
              MaisonCandleChart(
                candles: candles,
                upColor: up,
                downColor: TradingTokens.negative,
                gridColor: TradingTokens.borderSubtle,
                textColor: TradingTokens.textTertiary,
              ),
              if (pair.isNotEmpty)
                Positioned(
                  top: TradingTokens.spaceXs,
                  left: TradingTokens.spaceSm,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: TradingTokens.spaceXs,
                      vertical: TradingTokens.spaceXxs,
                    ),
                    decoration: BoxDecoration(
                      color: TradingTokens.surfacePanel.withValues(alpha: 0.9),
                      border: Border.all(color: TradingTokens.borderDefault),
                    ),
                    child: Text(
                      pair,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        weight: FontWeight.w700,
                        color: TradingTokens.textPrimary,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
