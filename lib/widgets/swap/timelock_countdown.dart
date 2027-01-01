import 'package:flutter/material.dart';
import '../../utils/trading_tokens.dart';

class TimelockCountdown extends StatelessWidget {
  const TimelockCountdown({
    super.key,
    required this.timeoutHeight,
    required this.currentHeight,
    required this.requiredConfirmations,
    required this.state,
    required this.confirmations,
  });

  final int? timeoutHeight;
  final int? currentHeight;
  final int requiredConfirmations;
  final String state;
  final int? confirmations;

  bool get _isTerminal {
    const Set<String> terminal = {
      'ADAPTOR_XFG_SPENT',
      'ADAPTOR_REFUNDED',
      'AFK_CLAIMED',
      'AFK_REFUNDED',
      'FAILED',
      'XFG_REFUNDED',
      'XFG_CLAIMED',
      'CTR_CLAIMED',
      'CTR_REFUNDED',
    };
    return terminal.contains(state);
  }

  bool get _isFailed => state.contains('FAILED') || state.contains('REFUND');

  @override
  Widget build(BuildContext context) {
    if (timeoutHeight == null || currentHeight == null) {
      return Text(
        'TIMELOCK — AWAITING HEIGHTS',
        style: TradingTokens.mono(
          size: TradingTokens.sizeTertiary,
          color: TradingTokens.textTertiary,
        ),
      );
    }
    final th = timeoutHeight!;
    final ch = currentHeight!;
    final remaining = th - ch;
    final isRefundable = remaining <= 0;
    final Color urgency = remaining < 10
        ? TradingTokens.negative
        : remaining < 50
        ? TradingTokens.accent
        : TradingTokens.positive;
    final progress = th <= 0 ? 0.0 : ((th - remaining) / th).clamp(0.0, 1.0);
    final headline = isRefundable
        ? 'REFUNDABLE NOW'
        : 'XFG REFUNDABLE IN $remaining BLOCKS';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.hourglass_bottom, size: 12, color: urgency),
            const SizedBox(width: TradingTokens.spaceXs),
            Expanded(
              child: Text(
                headline,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeSecondary,
                  weight: FontWeight.w700,
                  color: urgency,
                ),
              ),
            ),
            Text(
              '#$ch / #$th',
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            ),
          ],
        ),
        const SizedBox(height: TradingTokens.spaceXs),
        LinearProgressIndicator(
          value: progress,
          minHeight: 3,
          backgroundColor: TradingTokens.surfacePanel,
          valueColor: AlwaysStoppedAnimation<Color>(urgency),
        ),
        const SizedBox(height: TradingTokens.spaceXs),
        Text(
          'Counterparty timeout expires before XFG timeout (safe gap).',
          style: TradingTokens.prose(
            size: TradingTokens.sizeTertiary,
            color: TradingTokens.textTertiary,
          ),
        ),
        if (_isTerminal && _isFailed) ...[
          const SizedBox(height: TradingTokens.spaceXs),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
              vertical: TradingTokens.spaceXs,
            ),
            decoration: BoxDecoration(
              color: TradingTokens.accentTint,
              border: Border.all(color: TradingTokens.accentSubtle),
            ),
            child: Row(
              children: [
                const Icon(Icons.replay, size: 12, color: TradingTokens.accent),
                const SizedBox(width: TradingTokens.spaceXs),
                Expanded(
                  child: Text(
                    state == 'ADAPTOR_REFUNDED' || state == 'AFK_REFUNDED'
                        ? 'REFUNDED — FUNDS RETURNED VIA TIMELOCK'
                        : 'TERMINAL — $state',
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeTertiary,
                      weight: FontWeight.w600,
                      color: TradingTokens.accent,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
