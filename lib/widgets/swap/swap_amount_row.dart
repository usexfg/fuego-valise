import 'package:flutter/material.dart';
import '../../models/chain_info.dart';
import '../../services/swap_daemon_client.dart';
import '../../utils/trading_tokens.dart';
import '../../utils/xfg_ticker.dart';
import '../trading/trading_primitives.dart';

class SwapAmountRow extends StatelessWidget {
  const SwapAmountRow({super.key, required this.swap});

  final SwapInfo swap;

  String _formatCtr(double amount, String ticker) {
    final int dec = ChainInfo.decimals[ticker] ?? 7;
    final int frac = dec >= 18
        ? 6
        : dec == 8
        ? 6
        : dec == 9
        ? 5
        : 4;
    return amount.toStringAsFixed(frac);
  }

  void _showFeeSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: TradingTokens.surfaceRaised,
      barrierColor: TradingTokens.surfaceOverlay,
      shape: TradingTokens.sharpShape,
      builder: (BuildContext ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(TradingTokens.spaceMd),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'PROTOCOL FEE — 1.00%',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizePrimary,
                    weight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: TradingTokens.spaceXs),
                Text(
                  'Every atomic swap pays a flat 1% protocol fee from the XFG leg:',
                  style: TradingTokens.prose(size: TradingTokens.sizeSecondary),
                ),
                const SizedBox(height: TradingTokens.spaceSm),
                _feeSplitRow('69%', 'CD Yield', TradingTokens.positive),
                _feeSplitRow('20%', 'Treasury', TradingTokens.accent),
                _feeSplitRow('11%', 'Bonus Pool', TradingTokens.textSecondary),
                const SizedBox(height: TradingTokens.spaceSm),
                Text(
                  'Counterparty-chain network fees are separate and displayed when reported by the daemon.',
                  style: TradingTokens.prose(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.textTertiary,
                  ),
                ),
                const SizedBox(height: TradingTokens.spaceMd),
                OutlinedButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: TradingTokens.outlineButton(),
                  child: const Text('CLOSE (ESC)'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final pairName = swap.pairName;
    final xfgStr = swap.xfgAmountDecimal.toStringAsFixed(2);
    final ctrStr = _formatCtr(swap.ctrAmountDecimal, pairName);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('YOU SEND', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXxs),
                  xfgAmount(
                    xfgStr,
                    style: TradingTokens.mono(
                      size: TradingTokens.sizePrimary,
                      weight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: TradingTokens.spaceSm,
              ),
              child: Text(
                '→',
                style: TradingTokens.mono(
                  size: TradingTokens.sizeStandard,
                  color: TradingTokens.textTertiary,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text('YOU RECEIVE', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXxs),
                  Text(
                    '$ctrStr $pairName',
                    textAlign: TextAlign.right,
                    style: TradingTokens.mono(
                      size: TradingTokens.sizePrimary,
                      weight: FontWeight.w700,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: TradingTokens.spaceSm),
        TradingFocusable(
          onTap: () => _showFeeSheet(context),
          tooltip: 'Inspect protocol fee breakdown',
          padding: const EdgeInsets.symmetric(vertical: TradingTokens.spaceXs),
          child: Row(
            children: [
              Icon(
                Icons.info_outline,
                size: 12,
                color: TradingTokens.textTertiary,
              ),
              const SizedBox(width: TradingTokens.spaceXs),
              Expanded(
                child: Text(
                  'PROTOCOL FEE 1% (69% CD / 11% BONUS / 20% TREASURY)',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.textTertiary,
                  ),
                ),
              ),
              const Icon(Icons.open_in_new, size: 10, color: TradingTokens.accent),
            ],
          ),
        ),
      ],
    );
  }
}

Widget _feeSplitRow(String pct, String label, Color color) {
  return Container(
    padding: const EdgeInsets.symmetric(vertical: TradingTokens.spaceXs),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: TradingTokens.borderSubtle)),
    ),
    child: Row(
      children: [
        Container(width: 8, height: 8, color: color),
        const SizedBox(width: TradingTokens.spaceSm),
        Text(
          label,
          style: TradingTokens.prose(
            size: TradingTokens.sizeSecondary,
            color: TradingTokens.textPrimary,
          ),
        ),
        const Spacer(),
        Text(
          pct,
          style: TradingTokens.mono(
            size: TradingTokens.sizeSecondary,
            weight: FontWeight.w700,
            color: color,
          ),
        ),
      ],
    ),
  );
}
