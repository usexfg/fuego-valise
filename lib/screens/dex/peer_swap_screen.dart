import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../bloc/dex/dex_cubit.dart';
import '../../main.dart';
import '../../services/swap_daemon_client.dart';
import '../../services/swap_notification_service.dart';
import '../../utils/trading_tokens.dart';
import '../../widgets/swap/confirmation_cluster.dart';
import '../../widgets/swap/contract_inspector_sheet.dart';
import '../../widgets/swap/failure_card.dart';
import '../../widgets/swap/swap_amount_row.dart';
import '../../widgets/swap/swap_card.dart';
import '../../widgets/swap/swap_receipt.dart';
import '../../widgets/swap/swap_timeline_stepper.dart';
import '../../widgets/swap/timelock_countdown.dart';
import '../../widgets/trading/trading_primitives.dart';

class PeerSwapScreen extends StatefulWidget {
  const PeerSwapScreen({super.key});

  @override
  State<PeerSwapScreen> createState() => _PeerSwapScreenState();
}

class _PeerSwapScreenState extends State<PeerSwapScreen> {
  final TextEditingController _amountController = TextEditingController();
  final TextEditingController _counterpartyAmountController =
      TextEditingController();
  final TextEditingController _peerController = TextEditingController();
  final TextEditingController _peerKeyController = TextEditingController();
  String? _formError;
  String _activeFilter = 'All';
  String? _chainFilter;
  String _historyFilter = 'All';
  bool _spvWired = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_spvWired) {
      _spvWired = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(context.read<DexCubit>().refreshSwapDaemon());
        try {
          SwapNotificationService.init(daemonManager.eventBus, context);
        } catch (_) {}
      });
    }
  }

  @override
  void dispose() {
    SwapNotificationService.dispose();
    _amountController.dispose();
    _counterpartyAmountController.dispose();
    _peerController.dispose();
    _peerKeyController.dispose();
    super.dispose();
  }

  Future<void> _initiateSwap(DexState state) async {
    final chain = state.selectedSwapChain;
    if (chain == null || !chain.executable) {
      setState(() => _formError = 'Select a ready swap chain');
      return;
    }
    try {
      final xfgAmount = SwapDaemonClient.xfgToAtomic(
        _amountController.text.trim(),
      );
      final counterpartyAmount = SwapDaemonClient.counterpartyToAtomic(
        _counterpartyAmountController.text.trim(),
        chain.decimals,
      );
      final peer = _peerController.text.trim();
      final peerKey = _peerKeyController.text.trim();
      final confirmed = await _requireTypedConfirmation(
        title: 'Initiate Swap',
        rows: [
          ('CHAIN', '${chain.ticker} (${chain.name})'),
          ('SEND XFG (ATOMIC)', xfgAmount),
          ('RECEIVE ${chain.ticker} (ATOMIC)', counterpartyAmount),
          ('PEER', peer.isEmpty ? '—' : peer),
        ],
        action: 'INITIATE SWAP',
      );
      if (!confirmed || !mounted) return;
      setState(() => _formError = null);
      await context.read<DexCubit>().initiateCrossChainSwap(
        pair: chain.key,
        xfgAmount: xfgAmount,
        ctrAmount: counterpartyAmount,
        peer: peer,
        expectedPeerPubkey: peerKey,
      );
    } catch (error) {
      setState(() => _formError = error.toString());
    }
  }

  Future<void> _acceptSwap(SwapInfo swap) async {
    final confirmed = await _requireTypedConfirmation(
      title: 'Accept Swap',
      rows: [
        ('SWAP ID', swap.swapId),
        ('PAIR', swap.pairName),
        ('XFG', swap.xfgAmountDecimal.toStringAsFixed(4)),
        ('CTR', '${swap.ctrAmountDecimal.toStringAsFixed(6)} ${swap.pairName}'),
      ],
      action: 'ACCEPT SWAP',
    );
    if (!confirmed || !mounted) return;
    await context.read<DexCubit>().acceptSwap(swap.swapId);
  }

  Future<void> _refundSwap(SwapInfo swap) async {
    final confirmed = await _requireTypedConfirmation(
      title: 'Refund Swap',
      rows: [
        ('SWAP ID', swap.swapId),
        ('PAIR', swap.pairName),
        ('STATE', swap.displayState),
      ],
      action: 'TRIGGER REFUND',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    await context.read<DexCubit>().refundSpvSwap(swap.swapId);
  }

  Future<bool> _requireTypedConfirmation({
    required String title,
    required List<(String, String)> rows,
    required String action,
    bool destructive = false,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (_) => _PeerTypedConfirmDialog(
        title: title,
        rows: rows,
        action: action,
        destructive: destructive,
      ),
    );
    return confirmed == true;
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<DexCubit, DexState>(
      builder: (BuildContext context, DexState state) {
        final String ticker = state.selectedSwapChain?.ticker ?? 'ASSET';
        final List<SwapInfo> allActive = state.spvSwaps
            .where((SwapInfo s) => !s.isTerminal)
            .toList();
        final List<SwapInfo> allHistory = state.spvSwaps
            .where((SwapInfo s) => s.isTerminal)
            .toList();
        final List<SwapInfo> active = _filtered(allActive);
        final List<SwapInfo> history = _filtered(allHistory);

        return Container(
          color: TradingTokens.surfacePanel,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(TradingTokens.spaceSm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _headerNote(),
                const SizedBox(height: TradingTokens.spaceSm),
                _chainSelector(state),
                const SizedBox(height: TradingTokens.spaceSm),
                _form(state, ticker),
                if (_formError != null) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  TradingErrorBanner(
                    message: _formError!,
                    onDismiss: () => setState(() => _formError = null),
                  ),
                ],
                if (state.lastResult != null) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  Container(
                    padding: const EdgeInsets.all(TradingTokens.spaceSm),
                    decoration: BoxDecoration(
                      color: TradingTokens.positiveTint,
                      border: Border.all(color: TradingTokens.positiveSubtle),
                    ),
                    child: Text(
                      state.lastResult!,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        color: TradingTokens.positive,
                      ),
                    ),
                  ),
                ],
                if (state.error != null) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  TradingErrorBanner(
                    message: state.error!,
                    onRetry: () => context.read<DexCubit>().refreshSwapDaemon(),
                    onDismiss: () => context.read<DexCubit>().clearError(),
                  ),
                ],
                if (allActive.isNotEmpty || allHistory.isNotEmpty) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  _filterBar(state),
                ],
                if (active.isNotEmpty) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  _activeSection(active),
                ],
                if (history.isNotEmpty) ...[
                  const SizedBox(height: TradingTokens.spaceMd),
                  _historySection(history),
                ],
                if (allActive.isEmpty && allHistory.isEmpty) ...[
                  const SizedBox(height: TradingTokens.spaceSm),
                  const _EmptySwapsHint(),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  List<SwapInfo> _filtered(List<SwapInfo> swaps) {
    List<SwapInfo> out = swaps;
    if (_chainFilter != null) {
      out = out.where((SwapInfo s) => s.pairName == _chainFilter).toList();
    }
    if (_activeFilter == 'Active') {
      out = out.where((SwapInfo s) => !s.isTerminal).toList();
    } else if (_activeFilter == 'Landed') {
      out = out.where((SwapInfo s) => s.isLanded).toList();
    } else if (_activeFilter == 'History') {
      out = out.where((SwapInfo s) => s.isTerminal).toList();
    }
    return out;
  }

  Widget _headerNote() {
    return Container(
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfaceRaised,
        border: Border.all(color: TradingTokens.borderDefault),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const TradingStatusBadge(
            label: 'P2P DIRECT',
            color: TradingTokens.accent,
          ),
          const SizedBox(width: TradingTokens.spaceSm),
          Expanded(
            child: Text(
              'Direct atomic swaps with a chosen counterparty after exchanging endpoints and amounts out-of-band.',
              style: TradingTokens.prose(size: TradingTokens.sizeTertiary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chainSelector(DexState state) {
    if (state.swapChains.isEmpty) {
      return TradingErrorBanner(
        message:
            state.swapDaemonError ?? 'No protocol chains reported by xfg-swapd',
        onRetry: () => context.read<DexCubit>().refreshSwapDaemon(),
      );
    }
    return Wrap(
      spacing: TradingTokens.spaceXs,
      runSpacing: TradingTokens.spaceXs,
      children: state.swapChains.map((SwapChain chain) {
        final selected = chain.id == state.selectedSwapChainId;
        return Opacity(
          opacity: chain.executable ? 1.0 : 0.45,
          child: TradingFocusable(
            onTap: chain.executable
                ? () => context.read<DexCubit>().selectSwapChain(chain.id)
                : null,
            tooltip: chain.executable
                ? chain.name
                : (chain.readinessError.isEmpty
                      ? '${chain.name} is not ready'
                      : chain.readinessError),
            selected: selected,
            selectedColor: TradingTokens.surfaceActive,
            backgroundColor: TradingTokens.surfaceRaised,
            borderColor: selected
                ? TradingTokens.accent
                : TradingTokens.borderDefault,
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
              vertical: TradingTokens.spaceXs,
            ),
            child: Text(
              chain.ticker,
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                weight: FontWeight.w700,
                color: selected
                    ? TradingTokens.accent
                    : TradingTokens.textSecondary,
              ),
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _filterBar(DexState state) {
    const List<String> tabs = ['All', 'Active', 'Landed', 'History'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: TradingTokens.spaceXs,
          runSpacing: TradingTokens.spaceXs,
          children: [
            for (final tab in tabs)
              TradingFocusable(
                onTap: () {
                  unawaited(HapticFeedback.selectionClick());
                  setState(() => _activeFilter = tab);
                },
                selected: _activeFilter == tab,
                selectedColor: TradingTokens.surfaceActive,
                backgroundColor: TradingTokens.surfaceRaised,
                borderColor: _activeFilter == tab
                    ? TradingTokens.accent
                    : TradingTokens.borderDefault,
                padding: const EdgeInsets.symmetric(
                  horizontal: TradingTokens.spaceSm,
                  vertical: TradingTokens.spaceXs,
                ),
                child: Text(
                  tab.toUpperCase(),
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    weight: FontWeight.w700,
                    color: _activeFilter == tab
                        ? TradingTokens.textPrimary
                        : TradingTokens.textTertiary,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: TradingTokens.spaceXs),
        Wrap(
          spacing: TradingTokens.spaceXs,
          runSpacing: TradingTokens.spaceXs,
          children: [
            _chainFilterChip(null, 'ALL CHAINS'),
            for (final SwapChain chain in state.swapChains)
              _chainFilterChip(chain.ticker, chain.ticker),
          ],
        ),
      ],
    );
  }

  Widget _chainFilterChip(String? chain, String label) {
    final selected = _chainFilter == chain;
    return TradingFocusable(
      onTap: () {
        unawaited(HapticFeedback.selectionClick());
        setState(() => _chainFilter = chain);
      },
      selected: selected,
      selectedColor: TradingTokens.surfaceActive,
      backgroundColor: TradingTokens.surfaceRaised,
      borderColor: selected ? TradingTokens.accent : TradingTokens.borderSubtle,
      padding: const EdgeInsets.symmetric(
        horizontal: TradingTokens.spaceXs,
        vertical: TradingTokens.spaceXxs,
      ),
      child: Text(
        label,
        style: TradingTokens.mono(
          size: TradingTokens.sizeTertiary,
          weight: FontWeight.w600,
          color: selected ? TradingTokens.accent : TradingTokens.textTertiary,
        ),
      ),
    );
  }

  Widget _form(DexState state, String ticker) {
    final chain = state.selectedSwapChain;
    final connected = state.isSwapDaemonConnected;
    final ready = connected && chain != null && chain.executable;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!connected) ...[
          TradingErrorBanner(
            message: 'xfg-swapd disconnected — start it from Settings',
            onRetry: () => context.read<DexCubit>().refreshSwapDaemon(),
          ),
          const SizedBox(height: TradingTokens.spaceSm),
        ],
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('XFG AMOUNT', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXs),
                  TextField(
                    controller: _amountController,
                    enabled: connected,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    textAlign: TextAlign.right,
                    decoration: TradingTokens.inputDecoration(
                      hintText: '100.00',
                    ),
                    style: TradingTokens.mono(size: TradingTokens.sizeStandard),
                  ),
                ],
              ),
            ),
            const SizedBox(width: TradingTokens.spaceSm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$ticker AMOUNT', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXs),
                  TextField(
                    controller: _counterpartyAmountController,
                    enabled: connected,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    textAlign: TextAlign.right,
                    decoration: TradingTokens.inputDecoration(
                      hintText: '0.0000',
                    ),
                    style: TradingTokens.mono(size: TradingTokens.sizeStandard),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: TradingTokens.spaceSm),
        Text('PEER ENDPOINT', style: TradingTokens.label()),
        const SizedBox(height: TradingTokens.spaceXs),
        TextField(
          controller: _peerController,
          enabled: connected,
          decoration: TradingTokens.inputDecoration(
            hintText: '192.168.1.100:18901',
          ),
          style: TradingTokens.mono(size: TradingTokens.sizeSecondary),
        ),
        const SizedBox(height: TradingTokens.spaceSm),
        Text('COUNTERPARTY SWAP PUBLIC KEY', style: TradingTokens.label()),
        const SizedBox(height: TradingTokens.spaceXs),
        TextField(
          controller: _peerKeyController,
          enabled: connected,
          autocorrect: false,
          enableSuggestions: false,
          decoration: TradingTokens.inputDecoration(
            hintText: '64 hex characters',
          ),
          style: TradingTokens.mono(size: TradingTokens.sizeSecondary),
        ),
        if (chain != null && !chain.executable) ...[
          const SizedBox(height: TradingTokens.spaceSm),
          TradingErrorBanner(
            message: chain.readinessError.isEmpty
                ? '${chain.name} is not ready'
                : chain.readinessError,
          ),
        ],
        const SizedBox(height: TradingTokens.spaceSm),
        ElevatedButton(
          onPressed: (state.isSwapInitiating || !ready)
              ? null
              : () => _initiateSwap(state),
          style: TradingTokens.solidButton(background: TradingTokens.positive),
          child: Text(
            state.isSwapInitiating ? 'INITIATING...' : '▲ INITIATE SWAP',
          ),
        ),
      ],
    );
  }

  Widget _activeSection(List<SwapInfo> active) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'ACTIVE SWAPS (${active.length})',
          style: TradingTokens.label(color: TradingTokens.textSecondary),
        ),
        const SizedBox(height: TradingTokens.spaceXs),
        for (final SwapInfo swap in active) ...[
          SwapCard(
            swap: swap,
            onTap: () => _showSwapDetail(swap),
            onAccept: swap.state == 'INITIATED'
                ? () => _acceptSwap(swap)
                : null,
            onRefund: !swap.isTerminal ? () => _refundSwap(swap) : null,
            onInspect: swap.ctrLockTxId != null && swap.ctrLockTxId!.isNotEmpty
                ? () => _showSwapDetail(swap)
                : null,
          ),
          const SizedBox(height: TradingTokens.spaceXs),
          SwapTimelineStepper(swap: swap),
          const SizedBox(height: TradingTokens.spaceXs),
          ConfirmationCluster(
            chain: swap.pairName,
            confirmations: swap.confirmations,
            requiredConfirmations: swap.requiredConfirmations,
            spvVerified: swap.spvVerified,
            blockHeight: swap.blockHeight,
            txid: swap.ctrLockTxId,
            spvError: swap.spvError,
          ),
          const SizedBox(height: TradingTokens.spaceSm),
          Container(
            height: TradingTokens.hairlineWidth,
            color: TradingTokens.borderDefault,
          ),
          const SizedBox(height: TradingTokens.spaceSm),
        ],
      ],
    );
  }

  Widget _historySection(List<SwapInfo> history) {
    final List<SwapInfo> filteredHistory = _filteredHistory(history);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'HISTORY (${filteredHistory.length})',
          style: TradingTokens.label(color: TradingTokens.textSecondary),
        ),
        const SizedBox(height: TradingTokens.spaceXs),
        _historyFilterChips(),
        const SizedBox(height: TradingTokens.spaceSm),
        for (final SwapInfo swap in filteredHistory) ...[
          if (swap.isFailedCommit)
            FailureCard(
              swap: swap,
              onRefund: () => _refundSwap(swap),
              onRetry: () {
                context.read<DexCubit>().loadSpvSwaps();
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      'Retrying SPV verification...',
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        color: TradingTokens.onSolid,
                      ),
                    ),
                    backgroundColor: TradingTokens.accent,
                    duration: const Duration(seconds: 3),
                  ),
                );
              },
              onContact: () {
                unawaited(HapticFeedback.selectionClick());
                final peer = swap.peerEndpoint;
                if (peer.isNotEmpty) {
                  Clipboard.setData(ClipboardData(text: peer));
                }
              },
            )
          else
            Opacity(
              opacity: 0.9,
              child: SwapCard(
                swap: swap,
                onTap: () => _showSwapDetail(swap),
                onInspect:
                    swap.ctrLockTxId != null && swap.ctrLockTxId!.isNotEmpty
                    ? () => _showSwapDetail(swap)
                    : null,
              ),
            ),
          const SizedBox(height: TradingTokens.spaceXs),
        ],
        if (filteredHistory.isEmpty)
          Container(
            padding: const EdgeInsets.all(TradingTokens.spaceSm),
            decoration: BoxDecoration(
              color: TradingTokens.surfaceRaised,
              border: Border.all(color: TradingTokens.borderDefault),
            ),
            child: Text(
              'No $_historyFilter swaps.',
              style: TradingTokens.prose(size: TradingTokens.sizeSecondary),
            ),
          ),
      ],
    );
  }

  List<SwapInfo> _filteredHistory(List<SwapInfo> history) {
    List<SwapInfo> out = history;
    if (_historyFilter == 'Success') {
      out = out.where((SwapInfo s) {
        if (!s.isTerminal || s.isFailedCommit) return false;
        if (s.state.contains('CLAIMED') || s.state.contains('SPENT')) {
          return true;
        }
        return !s.state.contains('REFUND') && !s.state.contains('FAILED');
      }).toList();
    } else if (_historyFilter == 'Refunded') {
      out = out.where((SwapInfo s) => s.state.contains('REFUND')).toList();
    } else if (_historyFilter == 'Failed') {
      out = out.where((SwapInfo s) {
        if (s.state.contains('FAILED')) return true;
        return s.isFailedCommit && !s.state.contains('REFUND');
      }).toList();
    }
    if (_chainFilter != null) {
      out = out.where((SwapInfo s) => s.pairName == _chainFilter).toList();
    }
    return out;
  }

  Widget _historyFilterChips() {
    const List<String> tabs = ['All', 'Success', 'Refunded', 'Failed'];
    return Wrap(
      spacing: TradingTokens.spaceXs,
      runSpacing: TradingTokens.spaceXs,
      children: [
        for (final tab in tabs)
          TradingFocusable(
            onTap: () {
              unawaited(HapticFeedback.selectionClick());
              setState(() => _historyFilter = tab);
            },
            selected: _historyFilter == tab,
            selectedColor: TradingTokens.surfaceActive,
            backgroundColor: TradingTokens.surfaceRaised,
            borderColor: _historyFilter == tab
                ? TradingTokens.accent
                : TradingTokens.borderDefault,
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
              vertical: TradingTokens.spaceXs,
            ),
            child: Text(
              tab.toUpperCase(),
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                weight: FontWeight.w700,
                color: _historyFilter == tab
                    ? TradingTokens.textPrimary
                    : TradingTokens.textTertiary,
              ),
            ),
          ),
      ],
    );
  }

  void _showSwapDetail(SwapInfo swap) {
    final String ts = swap.updatedAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(
            swap.updatedAt * 1000,
          ).toIso8601String()
        : '';
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: TradingTokens.surfaceRaised,
      barrierColor: TradingTokens.surfaceOverlay,
      shape: TradingTokens.sharpShape,
      isScrollControlled: true,
      builder: (BuildContext ctx) {
        return DraggableScrollableSheet(
          initialChildSize: 0.72,
          minChildSize: 0.4,
          maxChildSize: 0.92,
          expand: false,
          builder: (BuildContext context, ScrollController scrollController) {
            return SingleChildScrollView(
              controller: scrollController,
              padding: const EdgeInsets.all(TradingTokens.spaceMd),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'SWAP ${swap.swapId.length > 12 ? '${swap.swapId.substring(0, 12)}…' : swap.swapId}',
                          style: TradingTokens.mono(
                            size: TradingTokens.sizePrimary,
                            weight: FontWeight.w700,
                          ),
                        ),
                      ),
                      TradingStatusBadge(
                        label: swap.displayState.toUpperCase(),
                        color: swap.isFailedCommit
                            ? TradingTokens.negative
                            : (swap.isLanded
                                  ? TradingTokens.positive
                                  : TradingTokens.accent),
                      ),
                    ],
                  ),
                  if (ts.isNotEmpty) ...[
                    const SizedBox(height: TradingTokens.spaceXs),
                    Text(
                      ts,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeTertiary,
                        color: TradingTokens.textTertiary,
                      ),
                    ),
                  ],
                  const SizedBox(height: TradingTokens.spaceMd),
                  Text('TIMELINE', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXs),
                  SwapTimelineStepper(swap: swap),
                  const SizedBox(height: TradingTokens.spaceMd),
                  Text('CONFIRMATION', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXs),
                  ConfirmationCluster(
                    chain: swap.pairName,
                    confirmations: swap.confirmations,
                    requiredConfirmations: swap.requiredConfirmations,
                    spvVerified: swap.spvVerified,
                    blockHeight: swap.blockHeight,
                    txid: swap.ctrLockTxId,
                    spvError: swap.spvError,
                  ),
                  const SizedBox(height: TradingTokens.spaceMd),
                  Text('AMOUNTS & FEES', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXs),
                  SwapAmountRow(swap: swap),
                  const SizedBox(height: TradingTokens.spaceMd),
                  Text('TIMELOCK', style: TradingTokens.label()),
                  const SizedBox(height: TradingTokens.spaceXs),
                  TimelockCountdown(
                    timeoutHeight: swap.timeoutHeight,
                    currentHeight: swap.currentHeight,
                    requiredConfirmations: swap.requiredConfirmations,
                    state: swap.state,
                    confirmations: swap.confirmations,
                  ),
                  const SizedBox(height: TradingTokens.spaceMd),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () =>
                              showContractInspectorSheet(ctx, swap),
                          icon: const Icon(Icons.search, size: 14),
                          label: const Text('INSPECT CONTRACT'),
                          style: TradingTokens.outlineButton(),
                        ),
                      ),
                      const SizedBox(width: TradingTokens.spaceSm),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => showSwapReceiptSheet(ctx, swap),
                          icon: const Icon(Icons.receipt_long, size: 14),
                          label: const Text('RECEIPT'),
                          style: TradingTokens.outlineButton(),
                        ),
                      ),
                    ],
                  ),
                  if (swap.ctrLockTxId != null &&
                      swap.ctrLockTxId!.isNotEmpty) ...[
                    const SizedBox(height: TradingTokens.spaceMd),
                    Text('COUNTERPARTY TX', style: TradingTokens.label()),
                    const SizedBox(height: TradingTokens.spaceXs),
                    SelectableText(
                      swap.ctrLockTxId!,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        color: TradingTokens.textSecondary,
                      ),
                    ),
                    const SizedBox(height: TradingTokens.spaceXs),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          onPressed: () async {
                            unawaited(HapticFeedback.selectionClick());
                            await Clipboard.setData(
                              ClipboardData(text: swap.ctrLockTxId!),
                            );
                            if (ctx.mounted) {
                              ScaffoldMessenger.of(ctx).showSnackBar(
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
                          },
                          icon: const Icon(Icons.copy, size: 14),
                          label: const Text('COPY TXID'),
                          style: TradingTokens.outlineButton(),
                        ),
                        const SizedBox(width: TradingTokens.spaceSm),
                        ElevatedButton.icon(
                          onPressed: () async {
                            unawaited(HapticFeedback.selectionClick());
                            final url = swap.explorerUrl;
                            if (url == null || url.isEmpty) return;
                            final ok = await launchUrl(
                              Uri.parse(url),
                              mode: LaunchMode.externalApplication,
                            );
                            if (!ok && mounted) {
                              setState(() => _formError = 'Could not open $url');
                            }
                          },
                          icon: const Icon(Icons.open_in_new, size: 14),
                          label: const Text('EXPLORER'),
                          style: TradingTokens.solidButton(
                            background: TradingTokens.accent,
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: TradingTokens.spaceMd),
                  Wrap(
                    spacing: TradingTokens.spaceSm,
                    runSpacing: TradingTokens.spaceSm,
                    children: [
                      if (swap.state == 'INITIATED')
                        ElevatedButton(
                          onPressed: () async {
                            Navigator.pop(ctx);
                            await _acceptSwap(swap);
                          },
                          style: TradingTokens.solidButton(
                            background: TradingTokens.positive,
                          ),
                          child: const Text('▲ ACCEPT'),
                        ),
                      if (!swap.isTerminal)
                        OutlinedButton(
                          onPressed: () async {
                            Navigator.pop(ctx);
                            await _refundSwap(swap);
                          },
                          style: TradingTokens.outlineButton(
                            foreground: TradingTokens.negative,
                            borderColor: TradingTokens.negativeSubtle,
                          ),
                          child: const Text('▼ REFUND'),
                        ),
                      OutlinedButton(
                        onPressed: () => Navigator.pop(ctx),
                        style: TradingTokens.outlineButton(),
                        child: const Text('CLOSE (ESC)'),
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
}

class _PeerTypedConfirmDialog extends StatefulWidget {
  const _PeerTypedConfirmDialog({
    required this.title,
    required this.rows,
    required this.action,
    required this.destructive,
  });

  final String title;
  final List<(String, String)> rows;
  final String action;
  final bool destructive;

  @override
  State<_PeerTypedConfirmDialog> createState() =>
      _PeerTypedConfirmDialogState();
}

class _PeerTypedConfirmDialogState extends State<_PeerTypedConfirmDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final directional = widget.destructive
        ? TradingTokens.negative
        : TradingTokens.positive;
    return AlertDialog(
      backgroundColor: TradingTokens.surfaceRaised,
      shape: TradingTokens.sharpShape,
      titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      title: Row(
        children: [
          Text(
            widget.destructive ? '▼' : '▲',
            style: TradingTokens.mono(
              size: TradingTokens.sizeStandard,
              weight: FontWeight.w700,
              color: directional,
            ),
          ),
          const SizedBox(width: TradingTokens.spaceXs),
          Text(
            widget.title.toUpperCase(),
            style: TradingTokens.mono(
              size: TradingTokens.sizeStandard,
              weight: FontWeight.w700,
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (k, v) in widget.rows)
            Container(
              padding: const EdgeInsets.symmetric(
                vertical: TradingTokens.spaceXs,
              ),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: TradingTokens.borderSubtle),
                ),
              ),
              child: Row(
                children: [
                  Text(k, style: TradingTokens.label()),
                  const SizedBox(width: TradingTokens.spaceSm),
                  Expanded(
                    child: Text(
                      v,
                      textAlign: TextAlign.right,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: TradingTokens.spaceSm),
          Text('TYPE YES TO CONFIRM', style: TradingTokens.label()),
          const SizedBox(height: TradingTokens.spaceXs),
          TextField(
            controller: _controller,
            autofocus: true,
            textCapitalization: TextCapitalization.characters,
            style: TradingTokens.mono(size: TradingTokens.sizeStandard),
            decoration: TradingTokens.inputDecoration(hintText: 'YES'),
          ),
        ],
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context, false),
          style: TradingTokens.outlineButton(),
          child: const Text('CANCEL (ESC)'),
        ),
        ElevatedButton(
          onPressed: () =>
              Navigator.pop(context, _controller.text.trim() == 'YES'),
          style: TradingTokens.solidButton(background: directional),
          child: Text(widget.action),
        ),
      ],
    );
  }
}

class _EmptySwapsHint extends StatelessWidget {
  const _EmptySwapsHint();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfaceRaised,
        border: Border.all(color: TradingTokens.borderDefault),
      ),
      child: Row(
        children: [
          Icon(Icons.remove, color: TradingTokens.textTertiary, size: 16),
          const SizedBox(width: TradingTokens.spaceSm),
          Expanded(
            child: Text(
              'No direct swaps yet — initiate one above or fill an offer from the Offers panel.',
              style: TradingTokens.prose(size: TradingTokens.sizeSecondary),
            ),
          ),
        ],
      ),
    );
  }
}
