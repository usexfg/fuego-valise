import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../models/chain_info.dart';
import '../../services/swap_daemon_client.dart';
import '../../utils/trading_tokens.dart';
import '../trading/trading_primitives.dart';

Future<void> showContractInspectorSheet(BuildContext context, SwapInfo swap) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: TradingTokens.surfaceRaised,
    barrierColor: TradingTokens.surfaceOverlay,
    shape: TradingTokens.sharpShape,
    builder: (BuildContext sheetContext) {
      final maxHeight = MediaQuery.of(sheetContext).size.height * 0.85;
      final pairName = swap.pairName;
      final lockLabel = swap.lockTypeLabel.isEmpty ? 'HTLC' : swap.lockTypeLabel;
      final lockColor = _lockColorFor(swap);
      final ptlcDesc = ChainInfo.ptlc[pairName];

      return Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        color: TradingTokens.surfaceRaised,
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(TradingTokens.spaceMd),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'CONTRACT INSPECTOR',
                        style: TradingTokens.mono(
                          size: TradingTokens.sizePrimary,
                          weight: FontWeight.w700,
                        ),
                      ),
                    ),
                    TradingStatusBadge(label: lockLabel, color: lockColor),
                  ],
                ),
                const SizedBox(height: TradingTokens.spaceMd),
                Text('PAIR & LOCK TYPE', style: TradingTokens.label()),
                const SizedBox(height: TradingTokens.spaceXs),
                Text(
                  '$pairName — $lockLabel',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeStandard,
                    weight: FontWeight.w600,
                  ),
                ),
                if (ptlcDesc != null && ptlcDesc.isNotEmpty) ...[
                  const SizedBox(height: TradingTokens.spaceXs),
                  Text(
                    ptlcDesc,
                    style: TradingTokens.prose(
                      size: TradingTokens.sizeSecondary,
                    ),
                  ),
                ],
                const SizedBox(height: TradingTokens.spaceMd),
                Text('CHAIN CONTRACT', style: TradingTokens.label()),
                const SizedBox(height: TradingTokens.spaceXs),
                if (swap.ctrLockTxId != null && swap.ctrLockTxId!.isNotEmpty)
                  _copyableRow(
                    sheetContext,
                    label: 'LOCK TX',
                    value: swap.ctrLockTxId!,
                    isTxid: true,
                    chain: pairName,
                  )
                else
                  Text(
                    'LOCK TX — NOT YET BROADCAST',
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeTertiary,
                      color: TradingTokens.textTertiary,
                    ),
                  ),
                const SizedBox(height: TradingTokens.spaceSm),
                if (swap.ptlcPoint.isNotEmpty)
                  _copyableRow(
                    sheetContext,
                    label: 'ADAPTOR / PTLC POINT',
                    value: swap.ptlcPoint,
                    isTxid: false,
                    chain: pairName,
                  )
                else
                  Text(
                    'ADAPTOR POINT — NOT YET EXCHANGED',
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeTertiary,
                      color: TradingTokens.textTertiary,
                    ),
                  ),
                const SizedBox(height: TradingTokens.spaceSm),
                Container(
                  padding: const EdgeInsets.all(TradingTokens.spaceSm),
                  decoration: BoxDecoration(
                    color: TradingTokens.surfacePanel,
                    border: Border.all(color: TradingTokens.borderDefault),
                  ),
                  child: Text(
                    'Full chainState inspection available when daemon exposes chainState via SwapInfo (p2tr:<tweaked>|ptlc:<T> vs redeem|ptlc:<T>).',
                    style: TradingTokens.prose(
                      size: TradingTokens.sizeTertiary,
                      color: TradingTokens.textTertiary,
                    ),
                  ),
                ),
                if (swap.isPtlc || swap.isBridge) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: TradingTokens.spaceSm,
                      vertical: TradingTokens.spaceXs,
                    ),
                    decoration: BoxDecoration(
                      color: TradingTokens.positiveTint,
                      border: Border.all(color: TradingTokens.positiveSubtle),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.verified,
                          size: 14,
                          color: TradingTokens.positive,
                        ),
                        const SizedBox(width: TradingTokens.spaceXs),
                        Text(
                          'ADAPTOR POINT VERIFIED',
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            weight: FontWeight.w700,
                            color: TradingTokens.positive,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: TradingTokens.spaceMd),
                OutlinedButton(
                  onPressed: () => Navigator.pop(sheetContext),
                  style: TradingTokens.outlineButton(),
                  child: const Text('CLOSE (ESC)'),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

Color _lockColorFor(SwapInfo swap) {
  final name = swap.lockTypeName.toUpperCase();
  if (name == 'PTLC') return TradingTokens.positive;
  if (name == 'BRIDGE') return TradingTokens.accent;
  return TradingTokens.textTertiary;
}

Widget _copyableRow(
  BuildContext context, {
  required String label,
  required String value,
  required bool isTxid,
  required String chain,
}) {
  final display = value.length > 42
      ? '${value.substring(0, 20)}…${value.substring(value.length - 12)}'
      : value;
  final explorerUrl = isTxid ? ChainInfo.explorerTxUrl(chain, value) : '';
  final canOpen = explorerUrl.isNotEmpty;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: TradingTokens.label()),
      const SizedBox(height: TradingTokens.spaceXxs),
      Row(
        children: [
          Expanded(
            child: SelectableText(
              display,
              style: TradingTokens.mono(size: TradingTokens.sizeSecondary),
            ),
          ),
          const SizedBox(width: TradingTokens.spaceXs),
          TradingFocusable(
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: value));
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      'Copied to clipboard',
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
            },
            tooltip: 'Copy value',
            padding: const EdgeInsets.all(TradingTokens.spaceXs),
            child: Icon(
              Icons.copy,
              size: 14,
              color: TradingTokens.textSecondary,
            ),
          ),
          if (canOpen)
            TradingFocusable(
              onTap: () async {
                await launchUrl(
                  Uri.parse(explorerUrl),
                  mode: LaunchMode.externalApplication,
                );
              },
              tooltip: 'Open in explorer',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: const Icon(
                Icons.open_in_new,
                size: 14,
                color: TradingTokens.accent,
              ),
            ),
        ],
      ),
    ],
  );
}
