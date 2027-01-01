import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/swap_daemon_client.dart';
import '../../utils/trading_tokens.dart';

enum FailureCause {
  reorg,
  timeout,
  headerPruned,
  notConfigured,
  dust,
  peerOffline,
  spvFailed,
}

FailureCause _cause(SwapInfo swap) {
  final state = swap.state;
  final err = (swap.spvError ?? '').toLowerCase();
  final stateLower = state.toLowerCase();
  if (state.contains('FAILED') && err.contains('reorg')) {
    return FailureCause.reorg;
  }
  if (err.contains('timeout') ||
      state == 'ADAPTOR_REFUNDED' ||
      state == 'AFK_REFUNDED') {
    return FailureCause.timeout;
  }
  if (err.contains('not found') || err.contains('header pruned')) {
    return FailureCause.headerPruned;
  }
  if (err.contains('chain client not configured')) {
    return FailureCause.notConfigured;
  }
  if (err.contains('insufficient') || err.contains('amount')) {
    return FailureCause.dust;
  }
  if (err.contains('peer') ||
      err.contains('offline') ||
      stateLower.contains('offline')) {
    return FailureCause.peerOffline;
  }
  return FailureCause.spvFailed;
}

String _causeLabel(FailureCause cause) {
  switch (cause) {
    case FailureCause.reorg:
      return 'REORG';
    case FailureCause.timeout:
      return 'TIMEOUT';
    case FailureCause.headerPruned:
      return 'HEADER PRUNED';
    case FailureCause.notConfigured:
      return 'NOT CONFIGURED';
    case FailureCause.dust:
      return 'DUST';
    case FailureCause.peerOffline:
      return 'PEER OFFLINE';
    case FailureCause.spvFailed:
      return 'SPV FAILED';
  }
}

String _causeDescription(FailureCause cause) {
  switch (cause) {
    case FailureCause.reorg:
      return 'Chain reorg detected — confirmation was rolled back. Retry verification.';
    case FailureCause.timeout:
      return 'Swap timed out — XFG escrow refunded via timelock.';
    case FailureCause.headerPruned:
      return 'Header pruned or not found — daemon cannot verify SPV. Retry or resync.';
    case FailureCause.notConfigured:
      return 'Chain client not configured — start xfg-swapd with --swap-config.';
    case FailureCause.dust:
      return 'Amount below chain minimum or dust limit — check fee + dust limit.';
    case FailureCause.peerOffline:
      return 'Peer offline — counterparty unreachable.';
    case FailureCause.spvFailed:
      return 'SPV verification failed — check daemon logs or retry.';
  }
}

bool _isRefundedState(String state) => state.contains('REFUND');

class FailureCard extends StatelessWidget {
  const FailureCard({
    super.key,
    required this.swap,
    required this.onRefund,
    this.onRetry,
    this.onContact,
  });

  final SwapInfo swap;
  final VoidCallback onRefund;
  final VoidCallback? onRetry;
  final VoidCallback? onContact;

  @override
  Widget build(BuildContext context) {
    final cause = _cause(swap);
    final causeLabel = _causeLabel(cause);
    final description = _causeDescription(cause);
    final refunded = _isRefundedState(swap.state);
    final title = refunded ? 'REFUNDED — $causeLabel' : 'FAILED — $causeLabel';
    final hasError = swap.spvError != null && swap.spvError!.isNotEmpty;
    final severityColor = refunded
        ? TradingTokens.accent
        : TradingTokens.negative;
    final isRefundable = _checkRefundable();
    final remaining = _remainingBlocks();

    return Container(
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfaceRaised,
        border: Border.all(
          color: refunded
              ? TradingTokens.accentSubtle
              : TradingTokens.negativeSubtle,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline, color: severityColor, size: 16),
              const SizedBox(width: TradingTokens.spaceSm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeStandard,
                        weight: FontWeight.w700,
                        color: severityColor,
                      ),
                    ),
                    const SizedBox(height: TradingTokens.spaceXs),
                    Text(
                      description,
                      style: TradingTokens.prose(
                        size: TradingTokens.sizeSecondary,
                      ),
                    ),
                    if (hasError) ...[
                      const SizedBox(height: TradingTokens.spaceXs),
                      SelectableText(
                        swap.spvError!,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeTertiary,
                          color: TradingTokens.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: TradingTokens.spaceSm),
          Wrap(
            spacing: TradingTokens.spaceXs,
            runSpacing: TradingTokens.spaceXs,
            children: [
              ElevatedButton(
                onPressed: isRefundable ? onRefund : null,
                style: TradingTokens.solidButton(
                  background: TradingTokens.negative,
                ),
                child: Text(
                  isRefundable
                      ? '▼ REFUND'
                      : remaining != null
                      ? 'REFUND IN $remaining BLOCKS'
                      : 'REFUND — AWAITING HEIGHTS',
                ),
              ),
              if (onRetry != null)
                OutlinedButton(
                  onPressed: onRetry,
                  style: TradingTokens.outlineButton(),
                  child: const Text('RETRY VERIFY'),
                ),
              if (onContact != null)
                OutlinedButton(
                  onPressed: () {
                    final peer = swap.peerEndpoint;
                    if (peer.isNotEmpty) {
                      Clipboard.setData(ClipboardData(text: peer));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            'Peer endpoint copied',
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
                    onContact!.call();
                  },
                  style: TradingTokens.outlineButton(),
                  child: const Text('COPY PEER'),
                ),
            ],
          ),
          if (!isRefundable && remaining != null) ...[
            const SizedBox(height: TradingTokens.spaceXs),
            Text(
              'HEIGHT ${swap.currentHeight} / TIMEOUT ${swap.timeoutHeight} · $remaining BLOCKS REMAINING',
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  bool _checkRefundable() {
    final ch = swap.currentHeight;
    final th = swap.timeoutHeight;
    return ch != null && th != null && ch >= th;
  }

  int? _remainingBlocks() {
    final ch = swap.currentHeight;
    final th = swap.timeoutHeight;
    if (ch == null || th == null) return null;
    final rem = th - ch;
    return rem <= 0 ? 0 : rem;
  }
}
