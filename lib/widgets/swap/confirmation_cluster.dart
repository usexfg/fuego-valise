import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../models/chain_info.dart';
import '../../utils/trading_tokens.dart';
import '../trading/trading_primitives.dart';

class ConfirmationCluster extends StatelessWidget {
  const ConfirmationCluster({
    super.key,
    required this.chain,
    required this.confirmations,
    required this.requiredConfirmations,
    required this.spvVerified,
    required this.blockHeight,
    required this.txid,
    required this.spvError,
  });

  final String chain;
  final int confirmations;
  final int requiredConfirmations;
  final bool spvVerified;
  final int blockHeight;
  final String? txid;
  final String? spvError;

  int get _required => requiredConfirmations > 0 ? requiredConfirmations : 6;

  bool get _hasError => spvError != null && spvError!.isNotEmpty;

  String get _statusText {
    if (_hasError) return 'SPV ERROR: $spvError';
    if (txid == null || txid!.isEmpty) return 'AWAITING COMMIT';
    if (confirmations == 0) return 'MEMPOOL · 0/$_required';
    if (!spvVerified) return '$confirmations/$_required (UNVERIFIED)';
    if (confirmations < _required) {
      return 'LANDED $confirmations/$_required · SPV #$blockHeight';
    }
    return 'CONFIRMED $confirmations/$_required · READY';
  }

  Future<void> _openExplorer(BuildContext context) async {
    final id = txid;
    if (id == null || id.isEmpty) return;
    final url = ChainInfo.explorerTxUrl(chain, id);
    if (url.isEmpty) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  Future<void> _copyTxid(BuildContext context) async {
    final id = txid;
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

  @override
  Widget build(BuildContext context) {
    final req = _required;
    final filled = confirmations.clamp(0, req);
    final progress = req > 0 ? (confirmations / req).clamp(0.0, 1.0) : 0.0;
    final hasTxid = txid != null && txid!.isNotEmpty;
    final explorerUrl = hasTxid ? ChainInfo.explorerTxUrl(chain, txid!) : '';
    final canOpen = explorerUrl.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: TradingTokens.spaceXs,
          runSpacing: TradingTokens.spaceXs,
          children: [for (int i = 0; i < req; i++) _buildTick(i, filled)],
        ),
        const SizedBox(height: TradingTokens.spaceXs),
        Text(
          _statusText,
          style: TradingTokens.mono(
            size: TradingTokens.sizeTertiary,
            weight: FontWeight.w600,
            color: _hasError
                ? TradingTokens.negative
                : (confirmations >= req && spvVerified
                      ? TradingTokens.positive
                      : TradingTokens.textSecondary),
          ),
        ),
        if (hasTxid) ...[
          const SizedBox(height: TradingTokens.spaceXs),
          Row(
            children: [
              Expanded(
                child: TradingFocusable(
                  onTap: () => _copyTxid(context),
                  tooltip: 'Copy lock transaction ID',
                  child: Text(
                    txid!,
                    style: TradingTokens.mono(
                      size: TradingTokens.sizeTertiary,
                      color: TradingTokens.textTertiary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              if (blockHeight > 0) ...[
                const SizedBox(width: TradingTokens.spaceSm),
                Text(
                  '#$blockHeight',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    weight: FontWeight.w700,
                    color: TradingTokens.accent,
                  ),
                ),
              ],
              if (canOpen) ...[
                const SizedBox(width: TradingTokens.spaceXs),
                TradingFocusable(
                  onTap: () => _openExplorer(context),
                  tooltip: 'Open transaction in explorer',
                  padding: const EdgeInsets.all(TradingTokens.spaceXxs),
                  child: const Icon(
                    Icons.open_in_new,
                    size: 12,
                    color: TradingTokens.accent,
                  ),
                ),
              ],
            ],
          ),
        ],
        const SizedBox(height: TradingTokens.spaceXs),
        LinearProgressIndicator(
          value: progress,
          minHeight: 3,
          backgroundColor: TradingTokens.surfacePanel,
          valueColor: AlwaysStoppedAnimation<Color>(
            _hasError
                ? TradingTokens.negative
                : (confirmations >= req && spvVerified
                      ? TradingTokens.positive
                      : TradingTokens.accent),
          ),
        ),
      ],
    );
  }

  Widget _buildTick(int index, int filled) {
    final isFilled = index < filled;
    final showCheck = isFilled && spvVerified;
    return Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(
        color: isFilled ? TradingTokens.positive : Colors.transparent,
        border: Border.all(
          color: isFilled
              ? TradingTokens.positive
              : TradingTokens.borderDefault,
          width: TradingTokens.hairlineWidth,
        ),
      ),
      child: showCheck
          ? const Icon(Icons.check, size: 8, color: TradingTokens.onSolid)
          : null,
    );
  }
}
