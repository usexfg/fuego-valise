import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/swap_daemon_client.dart';
import '../../utils/trading_tokens.dart';

class SwapReceipt {
  const SwapReceipt({
    required this.swapId,
    required this.pairName,
    required this.state,
    required this.displayState,
    required this.xfgAmountDecimal,
    required this.ctrAmountDecimal,
    required this.lockTypeName,
    required this.ptlcPoint,
    required this.ctrLockTxId,
    required this.confirmations,
    required this.requiredConfirmations,
    required this.blockHeight,
    required this.spvVerified,
    required this.currentHeight,
    required this.peerEndpoint,
    required this.createdAt,
    required this.updatedAt,
    required this.timeoutHeight,
    required this.explorerUrl,
  });

  final String swapId;
  final String pairName;
  final String state;
  final String displayState;
  final double xfgAmountDecimal;
  final double ctrAmountDecimal;
  final String lockTypeName;
  final String ptlcPoint;
  final String? ctrLockTxId;
  final int confirmations;
  final int requiredConfirmations;
  final int blockHeight;
  final bool spvVerified;
  final int? currentHeight;
  final String peerEndpoint;
  final int createdAt;
  final int updatedAt;
  final int? timeoutHeight;
  final String? explorerUrl;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'swapId': swapId,
    'pairName': pairName,
    'state': state,
    'displayState': displayState,
    'xfgAmountDecimal': xfgAmountDecimal,
    'ctrAmountDecimal': ctrAmountDecimal,
    'lockTypeName': lockTypeName,
    'ptlcPoint': ptlcPoint,
    'ctrLockTxId': ctrLockTxId,
    'confirmations': confirmations,
    'requiredConfirmations': requiredConfirmations,
    'blockHeight': blockHeight,
    'spvVerified': spvVerified,
    'currentHeight': currentHeight,
    'peerEndpoint': peerEndpoint,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'timeoutHeight': timeoutHeight,
    'explorerUrl': explorerUrl,
  };
}

Map<String, dynamic> buildReceipt(SwapInfo swap) {
  return SwapReceipt(
    swapId: swap.swapId,
    pairName: swap.pairName,
    state: swap.state,
    displayState: swap.displayState,
    xfgAmountDecimal: swap.xfgAmountDecimal,
    ctrAmountDecimal: swap.ctrAmountDecimal,
    lockTypeName: swap.lockTypeName,
    ptlcPoint: swap.ptlcPoint,
    ctrLockTxId: swap.ctrLockTxId,
    confirmations: swap.confirmations,
    requiredConfirmations: swap.requiredConfirmations,
    blockHeight: swap.blockHeight,
    spvVerified: swap.spvVerified,
    currentHeight: swap.currentHeight,
    peerEndpoint: swap.peerEndpoint,
    createdAt: swap.createdAt,
    updatedAt: swap.updatedAt,
    timeoutHeight: swap.timeoutHeight,
    explorerUrl: swap.explorerUrl,
  ).toJson();
}

Future<void> showSwapReceiptSheet(BuildContext context, SwapInfo swap) async {
  final receiptMap = buildReceipt(swap);
  final pretty = const JsonEncoder.withIndent('  ').convert(receiptMap);
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: TradingTokens.surfaceRaised,
    barrierColor: TradingTokens.surfaceOverlay,
    shape: TradingTokens.sharpShape,
    isScrollControlled: true,
    builder: (BuildContext ctx) {
      return DraggableScrollableSheet(
        initialChildSize: 0.7,
        minChildSize: 0.4,
        maxChildSize: 0.92,
        expand: false,
        builder: (BuildContext context, ScrollController scrollController) {
          return Padding(
            padding: const EdgeInsets.all(TradingTokens.spaceMd),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'SWAP RECEIPT',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizePrimary,
                    weight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: TradingTokens.spaceXxs),
                Text(
                  swap.swapId,
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.textTertiary,
                  ),
                ),
                const SizedBox(height: TradingTokens.spaceSm),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(TradingTokens.spaceSm),
                    decoration: BoxDecoration(
                      color: TradingTokens.surfacePanel,
                      border: Border.all(color: TradingTokens.borderDefault),
                    ),
                    child: SingleChildScrollView(
                      controller: scrollController,
                      child: SelectableText(
                        pretty,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          color: TradingTokens.textSecondary,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: TradingTokens.spaceSm),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: pretty));
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Receipt JSON copied',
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
                        icon: const Icon(Icons.copy, size: 14),
                        label: const Text('COPY JSON'),
                        style: TradingTokens.outlineButton(),
                      ),
                    ),
                    const SizedBox(width: TradingTokens.spaceSm),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: pretty));
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Receipt copied to clipboard',
                                  style: TradingTokens.mono(
                                    size: TradingTokens.sizeSecondary,
                                    color: TradingTokens.onSolid,
                                  ),
                                ),
                                backgroundColor: TradingTokens.accent,
                                duration: const Duration(seconds: 3),
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.share, size: 14),
                        label: const Text('SHARE'),
                        style: TradingTokens.solidButton(
                          background: TradingTokens.accent,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      );
    },
  );
}

class SwapReceiptButton extends StatelessWidget {
  const SwapReceiptButton({super.key, required this.swap});

  final SwapInfo swap;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: () => showSwapReceiptSheet(context, swap),
      icon: const Icon(Icons.receipt_long, size: 14),
      label: const Text('RECEIPT'),
      style: TradingTokens.outlineButton(),
    );
  }
}
