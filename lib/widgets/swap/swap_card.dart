import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../services/swap_daemon_client.dart';
import '../../utils/trading_tokens.dart';
import '../../utils/xfg_ticker.dart';
import '../trading/trading_primitives.dart';

class SwapCard extends StatelessWidget {
  const SwapCard({
    super.key,
    required this.swap,
    required this.onTap,
    this.onRefund,
    this.onAccept,
    this.onInspect,
  });

  final SwapInfo swap;
  final VoidCallback onTap;
  final VoidCallback? onRefund;
  final VoidCallback? onAccept;
  final VoidCallback? onInspect;

  Color get _lockColor {
    final name = swap.lockTypeName.toUpperCase();
    if (name == 'PTLC') return TradingTokens.positive;
    if (name == 'BRIDGE') return TradingTokens.accent;
    return TradingTokens.textTertiary;
  }

  Color get _statusColor {
    if (swap.isTerminal) {
      if (swap.state.contains('REFUND') || swap.state.contains('FAILED')) {
        return TradingTokens.negative;
      }
      return TradingTokens.positive;
    }
    if (swap.isLanded) return TradingTokens.positive;
    if (swap.isWaitingSpv || swap.isSecretConfirmedSpv) {
      return TradingTokens.accent;
    }
    return TradingTokens.textSecondary;
  }

  Future<void> _copyShort(BuildContext context) async {
    final id = swap.ctrLockTxId;
    if (id == null || id.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: id));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Transaction ID copied',
            style: TradingTokens.mono(
              size: TradingTokens.sizeSecondary,
              color: TradingTokens.onSolid,
            ),
          ),
          backgroundColor: TradingTokens.positive,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _openExplorer(BuildContext context) async {
    final url = swap.explorerUrl;
    if (url == null || url.isEmpty) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final pairName = swap.pairName;
    final lockLabel = swap.lockTypeLabel.isEmpty ? 'HTLC' : swap.lockTypeLabel;
    return TradingFocusable(
      onTap: onTap,
      tooltip: 'Open swap ${swap.swapId}',
      backgroundColor: TradingTokens.surfaceRaised,
      borderColor: TradingTokens.borderDefault,
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              TradingStatusBadge(
                label: pairName,
                color: TradingTokens.textPrimary,
              ),
              const SizedBox(width: TradingTokens.spaceXs),
              TradingStatusBadge(label: lockLabel, color: _lockColor),
              const Spacer(),
              TradingStatusBadge(
                label: swap.displayState.toUpperCase(),
                color: _statusColor,
              ),
            ],
          ),
          const SizedBox(height: TradingTokens.spaceSm),
          Row(
            children: [
              Flexible(
                child: xfgAmount(
                  swap.xfgAmountDecimal.toStringAsFixed(2),
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeStandard,
                    weight: FontWeight.w700,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: TradingTokens.spaceXs,
                ),
                child: Text(
                  '→',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeSecondary,
                    color: TradingTokens.textTertiary,
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  '${swap.ctrAmountDecimal.toStringAsFixed(4)} $pairName',
                  textAlign: TextAlign.right,
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeStandard,
                    weight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: TradingTokens.spaceXs),
          Row(
            children: [
              Expanded(
                child: Text(
                  'ID ${swap.swapId.length > 12 ? '${swap.swapId.substring(0, 12)}…' : swap.swapId}',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.textTertiary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (swap.ctrLockTxId != null && swap.ctrLockTxId!.isNotEmpty) ...[
                const SizedBox(width: TradingTokens.spaceSm),
                TradingFocusable(
                  onTap: () => _copyShort(context),
                  tooltip: 'Copy lock txid',
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        swap.shortTxid,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          color: TradingTokens.textSecondary,
                          decoration: TextDecoration.underline,
                          decorationColor: TradingTokens.textSecondary,
                        ),
                      ),
                      const SizedBox(width: TradingTokens.spaceXs),
                      TradingFocusable(
                        onTap: () => _openExplorer(context),
                        tooltip: 'Open in block explorer',
                        child: const Icon(
                          Icons.open_in_new,
                          size: 12,
                          color: TradingTokens.accent,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
          if (swap.isCommitSeen) ...[
            const SizedBox(height: TradingTokens.spaceSm),
            LinearProgressIndicator(
              value: swap.confirmationProgress,
              minHeight: 3,
              backgroundColor: TradingTokens.surfacePanel,
              valueColor: AlwaysStoppedAnimation<Color>(
                swap.isLanded ? TradingTokens.positive : TradingTokens.accent,
              ),
            ),
            const SizedBox(height: TradingTokens.spaceXs),
            Text(
              swap.isLanded
                  ? 'LANDED ${swap.confirmations}/${swap.requiredConfirmations} · SPV VERIFIED'
                  : swap.confirmations == 0
                  ? 'MEMPOOL · 0/${swap.requiredConfirmations}'
                  : '${swap.confirmations}/${swap.requiredConfirmations} CONFIRMATIONS',
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            ),
          ],
          if (onAccept != null || onRefund != null || onInspect != null) ...[
            const SizedBox(height: TradingTokens.spaceSm),
            Wrap(
              spacing: TradingTokens.spaceXs,
              runSpacing: TradingTokens.spaceXs,
              children: [
                if (onAccept != null)
                  ElevatedButton(
                    onPressed: onAccept,
                    style: TradingTokens.solidButton(
                      background: TradingTokens.positive,
                    ),
                    child: const Text('▲ ACCEPT'),
                  ),
                if (onRefund != null)
                  OutlinedButton(
                    onPressed: onRefund,
                    style: TradingTokens.outlineButton(
                      foreground: TradingTokens.negative,
                      borderColor: TradingTokens.negativeSubtle,
                    ),
                    child: const Text('▼ REFUND'),
                  ),
                if (onInspect != null)
                  OutlinedButton(
                    onPressed: onInspect,
                    style: TradingTokens.outlineButton(),
                    child: const Text('INSPECT'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
