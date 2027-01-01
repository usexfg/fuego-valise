import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../bloc/dex/dex_cubit.dart';
import '../../models/candlestick.dart';
import '../../models/chain_info.dart';
import '../../models/erc20_token.dart';
import '../../models/swap_models.dart';
import '../../services/price_history_service.dart';
import '../../services/swap_daemon_client.dart';
import '../../services/web3_multi_chain_service.dart';
import '../../utils/trading_tokens.dart';
import '../../utils/xfg_ticker.dart';
import '../../widgets/fuego_chart.dart';
import '../../widgets/trading/trading_primitives.dart';
import '../tokens/token_overview_screen.dart';
import 'peer_swap_screen.dart';

class DexScreen extends StatefulWidget {
  const DexScreen({super.key});

  @override
  State<DexScreen> createState() => _DexScreenState();
}

class _DexScreenState extends State<DexScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final _amountController = TextEditingController();
  final _rateController = TextEditingController();
  final _takerKeyController = TextEditingController();
  final _xmrAddressController = TextEditingController();
  final _amountFocus = FocusNode();

  List<Candlestick>? _candles;
  bool _candlesLoading = true;
  String? _localError;
  int _wideBottomTab = 0;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 4, vsync: this);
    _loadPriceData();
    _takerKeyController.addListener(_onTakerKeyChanged);
  }

  void _onTakerKeyChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadPriceData() async {
    final candles = await PriceHistoryService().loadAll();
    if (!mounted) return;
    setState(() {
      _candles = candles;
      _candlesLoading = false;
    });
  }

  @override
  void dispose() {
    _takerKeyController.removeListener(_onTakerKeyChanged);
    _tabController.dispose();
    _amountController.dispose();
    _rateController.dispose();
    _takerKeyController.dispose();
    _xmrAddressController.dispose();
    _amountFocus.dispose();
    super.dispose();
  }

  void _showShortcuts() {
    showTradingShortcutsDialog(
      context,
      title: 'DEX Shortcuts',
      bindings: const [
        ('Alt+P', 'Open pair search / selector'),
        ('Alt+R', 'Refresh offers, price & trades'),
        ('Alt+I', 'Open swap chain specifications'),
        ('Alt+G', 'Open PTLC / lock-type guide'),
        ('Alt+1 / 2 / 3 / 4', 'Focus Offers / Trade / Direct / History'),
        ('Shift+/', 'Show keyboard shortcuts'),
        ('Esc', 'Close active dialog or selector'),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<DexCubit, DexState>(
      builder: (context, state) {
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyP, alt: true): () =>
                _showChainSelector(state),
            const SingleActivator(LogicalKeyboardKey.keyR, alt: true): () =>
                context.read<DexCubit>().refresh(),
            const SingleActivator(LogicalKeyboardKey.keyI, alt: true):
                _showChainInfo,
            const SingleActivator(LogicalKeyboardKey.keyG, alt: true):
                _showPtlcGuide,
            const SingleActivator(LogicalKeyboardKey.digit1, alt: true): () =>
                _tabController.index = 0,
            const SingleActivator(LogicalKeyboardKey.digit2, alt: true): () =>
                _tabController.index = 1,
            const SingleActivator(LogicalKeyboardKey.digit3, alt: true): () =>
                _tabController.index = 2,
            const SingleActivator(LogicalKeyboardKey.digit4, alt: true): () =>
                _tabController.index = 3,
            const SingleActivator(LogicalKeyboardKey.slash, shift: true):
                _showShortcuts,
          },
          child: Focus(
            autofocus: false,
            child: Container(
              color: TradingTokens.surfaceBase,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeaderBar(state),
                  if (state.error != null)
                    TradingErrorBanner(
                      message: state.error!,
                      onRetry: () => context.read<DexCubit>().refresh(),
                      onDismiss: () => context.read<DexCubit>().clearError(),
                    ),
                  if (_localError != null)
                    TradingErrorBanner(
                      message: _localError!,
                      onDismiss: () => setState(() => _localError = null),
                    ),
                  if (state.lastResult != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: TradingTokens.spaceSm,
                        vertical: TradingTokens.spaceXs,
                      ),
                      decoration: BoxDecoration(
                        color: TradingTokens.positiveTint,
                        border: Border(
                          bottom: BorderSide(
                            color: TradingTokens.positiveSubtle,
                          ),
                        ),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.check,
                            size: 12,
                            color: TradingTokens.positive,
                          ),
                          const SizedBox(width: TradingTokens.spaceXs),
                          Expanded(
                            child: Text(
                              state.lastResult!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TradingTokens.mono(
                                size: TradingTokens.sizeTertiary,
                                color: TradingTokens.positive,
                                weight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        if (constraints.maxWidth >=
                            TradingTokens.breakpointWide) {
                          return _buildWideWorkspace(state);
                        }
                        return _buildCompactWorkspace(state);
                      },
                    ),
                  ),
                  _buildStatusBar(state),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeaderBar(DexState state) {
    final ticker = state.selectedPair.ticker;
    final chainType = ChainInfo.info[ticker]?['type'] ?? '';
    final lockType = state.lastLockType.isEmpty ? 'HTLC' : state.lastLockType;
    final p = state.price;
    final changeNum = double.tryParse(
      (p?.change24h ?? '').replaceAll('%', '').trim(),
    );

    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.of(context).padding.top,
        left: TradingTokens.spaceSm,
        right: TradingTokens.spaceSm,
      ),
      decoration: BoxDecoration(
        color: TradingTokens.surfacePanel,
        border: Border(
          bottom: BorderSide(color: TradingTokens.borderDefault),
        ),
      ),
      child: SizedBox(
        height: TradingTokens.headerBarHeight,
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    TradingFocusable(
                      onTap: () => _showChainSelector(state),
                      tooltip: 'Switch swap pair (Alt+P)',
                      backgroundColor: TradingTokens.surfaceRaised,
                      borderColor: TradingTokens.borderDefault,
                      padding: const EdgeInsets.symmetric(
                        horizontal: TradingTokens.spaceSm,
                        vertical: TradingTokens.spaceXs,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'XFG/$ticker',
                            style: TradingTokens.mono(
                              size: TradingTokens.sizeStandard,
                              weight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(width: TradingTokens.spaceXs),
                          Icon(
                            Icons.unfold_more,
                            size: 14,
                            color: TradingTokens.textSecondary,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: TradingTokens.spaceSm),
                    if (p != null) ...[
                      Text(
                        p.last,
                        style: TradingTokens.mono(
                          size: TradingTokens.sizePrimary,
                          weight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: TradingTokens.spaceSm),
                      if (changeNum != null)
                        TradingDirectionText(
                          text: p.change24h,
                          positive: changeNum >= 0,
                          neutral: changeNum == 0,
                          size: TradingTokens.sizeTertiary,
                        )
                      else
                        Text(
                          p.change24h.isEmpty ? '—' : p.change24h,
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            color: TradingTokens.textTertiary,
                          ),
                        ),
                    ] else
                      Text(
                        '—',
                        style: TradingTokens.mono(
                          size: TradingTokens.sizeStandard,
                          color: TradingTokens.textTertiary,
                        ),
                      ),
                    const SizedBox(width: TradingTokens.spaceSm),
                    if (chainType.isNotEmpty)
                      TradingStatusBadge(
                        label: chainType.toUpperCase(),
                        color: TradingTokens.textSecondary,
                      ),
                    const SizedBox(width: TradingTokens.spaceXs),
                    Semantics(
                      label: 'Lock type $lockType',
                      child: TradingStatusBadge(
                        label: lockType,
                        color: lockType == 'PTLC'
                            ? TradingTokens.accent
                            : TradingTokens.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: TradingTokens.spaceXs),
            TradingStatusBadge(
              label: state.isConnected ? 'LIVE' : 'OFFLINE',
              color: state.isConnected
                  ? TradingTokens.positive
                  : TradingTokens.negative,
            ),
            const SizedBox(width: TradingTokens.spaceXs),
            TradingFocusable(
              onTap: _showChainInfo,
              tooltip: 'Chain specifications (Alt+I)',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: Icon(
                Icons.info_outline,
                size: 14,
                color: TradingTokens.textSecondary,
              ),
            ),
            TradingFocusable(
              onTap: _showPtlcGuide,
              tooltip: 'PTLC lock guide (Alt+G)',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: const Icon(
                Icons.verified_outlined,
                size: 14,
                color: TradingTokens.accent,
              ),
            ),
            TradingFocusable(
              onTap: () => context.read<DexCubit>().refresh(),
              tooltip: 'Refresh offers & price (Alt+R)',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: Icon(
                Icons.refresh,
                size: 14,
                color: TradingTokens.textSecondary,
              ),
            ),
            TradingFocusable(
              onTap: _showShortcuts,
              tooltip: 'Keyboard shortcuts (Shift+?)',
              padding: const EdgeInsets.all(TradingTokens.spaceXs),
              child: Icon(
                Icons.keyboard,
                size: 14,
                color: TradingTokens.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWideWorkspace(DexState state) {
    return Container(
      color: TradingTokens.surfaceBase,
      padding: const EdgeInsets.all(TradingTokens.hairlineWidth),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 3, child: _buildChartPanel(state)),
                const SizedBox(height: TradingTokens.hairlineWidth),
                Expanded(flex: 2, child: _buildWideBottomPanel(state)),
              ],
            ),
          ),
          const SizedBox(width: TradingTokens.hairlineWidth),
          Expanded(flex: 3, child: _buildOrderbookPanel(state)),
          const SizedBox(width: TradingTokens.hairlineWidth),
          Expanded(flex: 3, child: _buildTradePanel(state)),
        ],
      ),
    );
  }

  Widget _buildWideBottomPanel(DexState state) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: TradingTokens.panelHeaderHeight,
          color: TradingTokens.surfaceRaised,
          child: Row(
            children: [
              _wideTabButton(
                'HISTORY (${state.recentTrades.length})',
                _wideBottomTab == 0,
                () => setState(() => _wideBottomTab = 0),
              ),
              _wideTabButton(
                'DIRECT SWAPS (${state.spvSwaps.length})',
                _wideBottomTab == 1,
                () => setState(() => _wideBottomTab = 1),
              ),
            ],
          ),
        ),
        Expanded(
          child: _wideBottomTab == 0
              ? _buildRecentTradesPanel(state)
              : const PeerSwapScreen(),
        ),
      ],
    );
  }

  Widget _wideTabButton(String label, bool active, VoidCallback onTap) {
    return TradingFocusable(
      onTap: onTap,
      selected: active,
      selectedColor: TradingTokens.surfaceActive,
      padding: const EdgeInsets.symmetric(
        horizontal: TradingTokens.spaceSm,
        vertical: TradingTokens.spaceXs,
      ),
      child: Text(
        label,
        style: TradingTokens.mono(
          size: TradingTokens.sizeTertiary,
          weight: active ? FontWeight.w700 : FontWeight.w500,
          color: active
              ? TradingTokens.textPrimary
              : TradingTokens.textTertiary,
        ),
      ),
    );
  }

  Widget _buildCompactWorkspace(DexState state) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: 220, child: _buildChartPanel(state)),
        Container(
          height: 30,
          decoration: BoxDecoration(
            color: TradingTokens.surfacePanel,
            border: Border(
              top: BorderSide(color: TradingTokens.borderDefault),
              bottom: BorderSide(color: TradingTokens.borderDefault),
            ),
          ),
          child: TabBar(
            controller: _tabController,
            labelColor: TradingTokens.textPrimary,
            unselectedLabelColor: TradingTokens.textTertiary,
            indicatorColor: TradingTokens.accent,
            indicatorWeight: 2,
            dividerColor: Colors.transparent,
            labelStyle: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              weight: FontWeight.w700,
            ),
            unselectedLabelStyle: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              weight: FontWeight.w500,
            ),
            tabs: [
              Tab(text: 'OFFERS (${state.offers.length})'),
              const Tab(text: 'TRADE'),
              Tab(text: 'DIRECT (${state.spvSwaps.length})'),
              Tab(text: 'HISTORY (${state.recentTrades.length})'),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _tabController,
            children: [
              _buildOrderbookPanel(state),
              _buildTradePanel(state),
              const PeerSwapScreen(),
              _buildRecentTradesPanel(state),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildChartPanel(DexState state) {
    final hasCandles = _candles != null && _candles!.isNotEmpty;
    final p = state.price;
    return TradingPanel(
      title: 'CHART · XFG/${state.selectedPair.ticker}',
      isLoading: _candlesLoading,
      isEmpty: !hasCandles,
      emptyMessage: 'No chart history available',
      trailing: p != null
          ? Text(
              'BID ${p.bid} · ASK ${p.ask} · 24H VOL ${p.volume24h}',
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            )
          : null,
      child: hasCandles
          ? FuegoChart(
              candles: _candles!,
              pair: 'XFG/${state.selectedPair.ticker}',
              bgColor: TradingTokens.surfaceBase,
            )
          : const SizedBox.shrink(),
    );
  }

  Widget _buildOrderbookPanel(DexState state) {
    return TradingPanel(
      title: 'OFFERS',
      count: state.offers.length,
      isLoading: state.isLoading && state.offers.isEmpty,
      isEmpty: state.offers.isEmpty,
      emptyMessage: state.isConnected
          ? 'No active P2P offers for XFG/${state.selectedPair.ticker}.'
          : 'Connecting to fuegod P2P orderbook...',
      emptyActionLabel: 'REFRESH',
      onEmptyAction: () => context.read<DexCubit>().refresh(),
      disconnected: !state.isConnected && !state.isLoading,
      lastUpdatedAt: state.lastUpdatedAt,
      onRetry: () => context.read<DexCubit>().refresh(),
      child: Column(
        children: [
          Container(
            height: TradingTokens.rowHeight,
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
            ),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: TradingTokens.borderSubtle),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: Text('SIDE / PAIR', style: TradingTokens.label()),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    'AMOUNT (XFG)',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    'RATE',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
                SizedBox(
                  width: 36,
                  child: Text(
                    'AGE',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
                const SizedBox(width: TradingTokens.spaceSm),
                SizedBox(
                  width: 52,
                  child: Text(
                    'ACTION',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: state.offers.length,
              itemExtent: TradingTokens.rowHeight + 2,
              itemBuilder: (context, i) => _offerRow(state.offers[i], state),
            ),
          ),
        ],
      ),
    );
  }

  Widget _offerRow(SwapOfferSdk o, DexState state) {
    final age = DateTime.now().difference(
      DateTime.fromMillisecondsSinceEpoch(o.createdAt * 1000),
    );
    final ageStr = age.inHours > 0
        ? '${age.inHours}h'
        : age.inMinutes > 0
        ? '${age.inMinutes}m'
        : '${age.inSeconds}s';
    final mine =
        o.makerPubKey.isNotEmpty &&
        o.makerPubKey == context.read<DexCubit>().makerPublicKeyHex();
    final isSelected = state.selectedOffer?.offerId == o.offerId;
    final dirColor = o.sellXfg
        ? TradingTokens.negative
        : TradingTokens.positive;
    final dirTint = o.sellXfg
        ? TradingTokens.negativeGhost
        : TradingTokens.positiveGhost;

    return TradingFocusable(
      onTap: () => _showOfferDetails(o),
      tooltip: 'Inspect offer ${o.offerId.substring(0, o.offerId.length.clamp(0, 8))}',
      selected: isSelected,
      selectedColor: TradingTokens.surfaceActive,
      backgroundColor: dirTint,
      child: Container(
        height: TradingTokens.rowHeight + 2,
        padding: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceSm),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: TradingTokens.borderSubtle),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              flex: 3,
              child: Text(
                '${o.sellXfg ? '▼' : '▲'} ${o.pairLabel}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeSecondary,
                  weight: FontWeight.w600,
                  color: dirColor,
                ),
              ),
            ),
            Expanded(
              flex: 3,
              child: Align(
                alignment: Alignment.centerRight,
                child: xfgAmount(
                  (o.amount / 1e7).toStringAsFixed(2),
                  plainTail: '',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeSecondary,
                    color: TradingTokens.textPrimary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            Expanded(
              flex: 3,
              child: Text(
                o.rateNum > 0 ? o.rate.toStringAsFixed(4) : '—',
                textAlign: TextAlign.right,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeSecondary,
                  color: TradingTokens.textSecondary,
                ),
              ),
            ),
            SizedBox(
              width: 36,
              child: Text(
                ageStr,
                textAlign: TextAlign.right,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeTertiary,
                  color: TradingTokens.textTertiary,
                ),
              ),
            ),
            const SizedBox(width: TradingTokens.spaceSm),
            SizedBox(
              width: 52,
              child: Align(
                alignment: Alignment.centerRight,
                child: mine
                    ? TradingFocusable(
                        onTap: () => _cancelOffer(o),
                        tooltip: 'Cancel working offer',
                        padding: const EdgeInsets.symmetric(
                          horizontal: TradingTokens.spaceXs,
                          vertical: TradingTokens.spaceXxs,
                        ),
                        borderColor: TradingTokens.negativeSubtle,
                        child: Text(
                          'CANCEL',
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            weight: FontWeight.w700,
                            color: TradingTokens.negative,
                          ),
                        ),
                      )
                    : TradingFocusable(
                        onTap: state.isConnected ? () => _fillOffer(o) : null,
                        tooltip: state.isConnected
                            ? 'Load offer into trade ticket'
                            : 'Disconnected',
                        padding: const EdgeInsets.symmetric(
                          horizontal: TradingTokens.spaceXs,
                          vertical: TradingTokens.spaceXxs,
                        ),
                        borderColor: state.isConnected
                            ? TradingTokens.positiveSubtle
                            : TradingTokens.borderSubtle,
                        child: Text(
                          'FILL',
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeTertiary,
                            weight: FontWeight.w700,
                            color: state.isConnected
                                ? TradingTokens.positive
                                : TradingTokens.textDisabled,
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _cancelOffer(SwapOfferSdk offer) async {
    final confirmed = await _requireTypedConfirmation(
      title: 'Cancel Offer',
      rows: [
        ('PAIR', offer.pairLabel),
        ('AMOUNT', '${(offer.amount / 1e7).toStringAsFixed(4)} XFG'),
        ('RATE', offer.rate.toStringAsFixed(6)),
      ],
      action: 'CANCEL OFFER',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    final cubit = context.read<DexCubit>();
    await cubit.cancelOffer(offerId: offer.offerId);
    if (!mounted) return;
    if (cubit.state.error == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            cubit.state.lastResult ?? 'Offer cancelled',
            style: TradingTokens.mono(
              size: TradingTokens.sizeSecondary,
              color: TradingTokens.onSolid,
              weight: FontWeight.w600,
            ),
          ),
          backgroundColor: TradingTokens.positive,
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  void _fillOffer(SwapOfferSdk offer) {
    _amountController.text = (offer.amount / 1e7).toStringAsFixed(4);
    _rateController.text = offer.rateNum > 0
        ? offer.rate.toStringAsFixed(4)
        : '';
    context.read<DexCubit>().selectOffer(offer);
    if (_tabController.index != 1) {
      _tabController.index = 1;
    }
    _amountFocus.requestFocus();
  }

  Future<void> _showOfferDetails(SwapOfferSdk offer) async {
    final action = await showDialog<String>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: TradingTokens.surfaceRaised,
        shape: TradingTokens.sharpShape,
        titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
        actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        title: Row(
          children: [
            Text(
              offer.sellXfg ? '▼' : '▲',
              style: TradingTokens.mono(
                size: TradingTokens.sizeStandard,
                weight: FontWeight.w700,
                color: offer.sellXfg
                    ? TradingTokens.negative
                    : TradingTokens.positive,
              ),
            ),
            const SizedBox(width: TradingTokens.spaceXs),
            Expanded(
              child: Text(
                offer.sellXfg
                    ? 'SELL XFG → ${offer.pair.ticker}'
                    : 'BUY XFG ← ${offer.pair.ticker}',
                style: TradingTokens.mono(
                  size: TradingTokens.sizeStandard,
                  weight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _offerDetailRow('PAIR', offer.pairLabel),
              _offerDetailRow(
                'REMAINING',
                '${(offer.amount / 1e7).toStringAsFixed(4)} XFG',
              ),
              _offerDetailRow(
                'RATE',
                '${offer.rate.toStringAsFixed(6)} ${offer.pair.ticker}/XFG',
              ),
              _offerDetailRow(
                'XFG / ${offer.pair.ticker}',
                offer.xfgPerCounterparty.toStringAsFixed(8),
              ),
              if (offer.makerPubKey.isNotEmpty)
                _offerDetailRow('MAKER', offer.makerPubKey),
              _offerDetailRow('OFFER ID', offer.offerId),
            ],
          ),
        ),
        actions: [
          OutlinedButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: offer.offerId));
              Navigator.pop(dialogContext, 'copy');
            },
            style: TradingTokens.outlineButton(),
            child: const Text('COPY ID'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, 'accept'),
            style: TradingTokens.solidButton(background: TradingTokens.positive),
            child: const Text('LOAD OFFER'),
          ),
        ],
      ),
    );
    if (!mounted || action != 'accept') return;
    _fillOffer(offer);
  }

  Widget _offerDetailRow(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: TradingTokens.spaceXs),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: TradingTokens.borderSubtle)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 100, child: Text(label, style: TradingTokens.label())),
          Expanded(
            child: SelectableText(
              value,
              textAlign: TextAlign.right,
              style: TradingTokens.mono(
                size: TradingTokens.sizeSecondary,
                color: TradingTokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTradePanel(DexState state) {
    final canSubmit = state.isConnected && !state.isLoading;
    final ticker = state.selectedPair.ticker;
    final ptlcUnsupported =
        state.requirePtlc &&
        !ChainInfo.isPtlcSupported(ticker) &&
        ticker != 'XMR' &&
        ticker != 'ZANO';

    return TradingPanel(
      title: 'ORDER TICKET · XFG/$ticker',
      disconnected: !state.isConnected && !state.isLoading,
      lastUpdatedAt: state.lastUpdatedAt,
      onRetry: () => context.read<DexCubit>().refresh(),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(TradingTokens.spaceSm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (state.selectedOffer != null)
              Container(
                margin: const EdgeInsets.only(bottom: TradingTokens.spaceSm),
                padding: const EdgeInsets.all(TradingTokens.spaceXs),
                decoration: BoxDecoration(
                  color: TradingTokens.accentTint,
                  border: Border.all(color: TradingTokens.accentSubtle),
                ),
                child: Row(
                  children: [
                    Text(
                      'TARGET OFFER',
                      style: TradingTokens.label(color: TradingTokens.accent),
                    ),
                    const Spacer(),
                    Text(
                      '${(state.selectedOffer!.amount / 1e7).toStringAsFixed(2)} XFG @ ${state.selectedOffer!.rate.toStringAsFixed(4)}',
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeTertiary,
                        color: TradingTokens.textPrimary,
                        weight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            Text('XFG AMOUNT', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _amountController,
              focusNode: _amountFocus,
              enabled: state.isConnected,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              decoration: TradingTokens.inputDecoration(hintText: '100.00'),
              style: TradingTokens.mono(
                size: TradingTokens.sizePrimary,
                weight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Text('RATE ($ticker / XFG)', style: TradingTokens.label()),
            const SizedBox(height: TradingTokens.spaceXs),
            TextField(
              controller: _rateController,
              enabled: state.isConnected,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.right,
              decoration: TradingTokens.inputDecoration(
                hintText: state.price?.ask ?? '0.0000',
              ),
              style: TradingTokens.mono(
                size: TradingTokens.sizePrimary,
                weight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            if (state.selectedChain != ChainTypeSdk.monero) ...[
              Text(
                '${state.selectedChain.symbol} RESERVE-PROOF KEY (LOCAL ONLY)',
                style: TradingTokens.label(),
              ),
              const SizedBox(height: TradingTokens.spaceXs),
              TextField(
                controller: _takerKeyController,
                enabled: state.isConnected,
                obscureText: true,
                decoration: TradingTokens.inputDecoration(
                  hintText: state.selectedChain.isEvm
                      ? '64-hex ETH key'
                      : state.selectedChain == ChainTypeSdk.solana
                      ? 'SOL keypair hex'
                      : 'WIF private key',
                ),
                style: TradingTokens.mono(size: TradingTokens.sizeSecondary),
              ),
            ] else ...[
              Text('XMR PRIMARY ADDRESS (LOCAL ONLY)', style: TradingTokens.label()),
              const SizedBox(height: TradingTokens.spaceXs),
              TextField(
                controller: _xmrAddressController,
                enabled: state.isConnected,
                decoration: TradingTokens.inputDecoration(hintText: '4…'),
                style: TradingTokens.mono(size: TradingTokens.sizeSecondary),
              ),
            ],
            if (state.selectedChain.isEvm) ...[
              const SizedBox(height: TradingTokens.spaceSm),
              _buildErc20Balances(state),
            ],
            const SizedBox(height: TradingTokens.spaceSm),
            Semantics(
              label: 'Require PTLC toggle',
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: TradingTokens.spaceSm,
                  vertical: TradingTokens.spaceXs,
                ),
                decoration: BoxDecoration(
                  color: TradingTokens.surfaceRaised,
                  border: Border.all(color: TradingTokens.borderDefault),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'REQUIRE PTLC (NO HTLC FALLBACK)',
                            style: TradingTokens.mono(
                              size: TradingTokens.sizeTertiary,
                              weight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            ChainInfo.isPtlcSupported(ticker)
                                ? 'Per-hop decorrelation + scriptless lock'
                                : 'HTLC-only chain — will abort if ON',
                            style: TradingTokens.prose(
                              size: TradingTokens.sizeTertiary,
                              color: TradingTokens.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: state.requirePtlc,
                      activeThumbColor: TradingTokens.accent,
                      onChanged: (v) =>
                          context.read<DexCubit>().toggleRequirePtlc(v),
                    ),
                  ],
                ),
              ),
            ),
            if (ptlcUnsupported) ...[
              const SizedBox(height: TradingTokens.spaceXs),
              const TradingErrorBanner(
                message:
                    'Chain aborts with Require PTLC ON — switch OFF for BRIDGE mode.',
              ),
            ],
            if (state.lastPtlcPoint.isNotEmpty) ...[
              const SizedBox(height: TradingTokens.spaceXs),
              Text(
                'T: ${state.lastPtlcPoint} · ${state.lastLockType}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeTertiary,
                  color: TradingTokens.textTertiary,
                ),
              ),
            ],
            const SizedBox(height: TradingTokens.spaceSm),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton(
                    onPressed: canSubmit ? () => _submitOffer(state) : null,
                    style: TradingTokens.solidButton(
                      background: TradingTokens.negative,
                    ),
                    child: Text(
                      state.isLoading ? 'WORKING...' : '▼ POST OFFER',
                    ),
                  ),
                ),
                const SizedBox(width: TradingTokens.spaceXs),
                Expanded(
                  child: ElevatedButton(
                    onPressed: canSubmit ? () => _requestSwap(state) : null,
                    style: TradingTokens.solidButton(
                      background: TradingTokens.positive,
                    ),
                    child: Text(
                      state.isLoading ? 'WORKING...' : '▲ REQUEST SWAP',
                    ),
                  ),
                ),
              ],
            ),
            if (state.price != null) ...[
              const SizedBox(height: TradingTokens.spaceSm),
              Container(
                padding: const EdgeInsets.all(TradingTokens.spaceSm),
                decoration: BoxDecoration(
                  color: TradingTokens.surfaceRaised,
                  border: Border.all(color: TradingTokens.borderDefault),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('MARKET QUOTE', style: TradingTokens.label()),
                    const SizedBox(height: TradingTokens.spaceXs),
                    _infoRow('BID', state.price!.bid),
                    _infoRow('ASK', state.price!.ask),
                    _infoRow('LAST', state.price!.last),
                    _infoRow('24H VOL', state.price!.volume24h),
                    _infoRow('24H CHG', state.price!.change24h),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: TradingTokens.spaceXxs),
    child: Row(
      children: [
        Text(label, style: TradingTokens.label()),
        const Spacer(),
        Text(
          value.isEmpty ? '—' : value,
          textAlign: TextAlign.right,
          style: TradingTokens.mono(
            size: TradingTokens.sizeSecondary,
            color: TradingTokens.textPrimary,
          ),
        ),
      ],
    ),
  );

  Widget _buildRecentTradesPanel(DexState state) {
    return TradingPanel(
      title: 'RECENT TRADES',
      count: state.recentTrades.length,
      isLoading: state.isLoading && state.recentTrades.isEmpty,
      isEmpty: state.recentTrades.isEmpty,
      emptyMessage: 'No settled trades on XFG/${state.selectedPair.ticker}.',
      disconnected: !state.isConnected && !state.isLoading,
      lastUpdatedAt: state.lastUpdatedAt,
      onRetry: () => context.read<DexCubit>().refresh(),
      child: Column(
        children: [
          Container(
            height: TradingTokens.rowHeight,
            padding: const EdgeInsets.symmetric(
              horizontal: TradingTokens.spaceSm,
            ),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: TradingTokens.borderSubtle),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: Text(
                    'AMOUNT (XFG)',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    'RATE',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    'BLOCK',
                    textAlign: TextAlign.right,
                    style: TradingTokens.label(),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: state.recentTrades.length,
              itemExtent: TradingTokens.rowHeight,
              itemBuilder: (context, i) => _tradeRow(state.recentTrades[i]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tradeRow(SwapTradeSdk t) => Container(
    height: TradingTokens.rowHeight,
    padding: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceSm),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: TradingTokens.borderSubtle)),
    ),
    child: Row(
      children: [
        Expanded(
          flex: 3,
          child: Align(
            alignment: Alignment.centerRight,
            child: xfgAmount(
              (t.amount / 1e7).toStringAsFixed(2),
              plainTail: '',
              style: TradingTokens.mono(
                size: TradingTokens.sizeSecondary,
                color: TradingTokens.textPrimary,
              ),
            ),
          ),
        ),
        Expanded(
          flex: 3,
          child: Text(
            t.price > 0 ? (t.amount / t.price).toStringAsFixed(4) : '—',
            textAlign: TextAlign.right,
            style: TradingTokens.mono(
              size: TradingTokens.sizeSecondary,
              color: TradingTokens.textSecondary,
            ),
          ),
        ),
        Expanded(
          flex: 2,
          child: Text(
            '#${t.timestamp}',
            textAlign: TextAlign.right,
            style: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              color: TradingTokens.textTertiary,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _buildStatusBar(DexState state) {
    return Container(
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: TradingTokens.spaceSm),
      decoration: BoxDecoration(
        color: TradingTokens.surfacePanel,
        border: Border(top: BorderSide(color: TradingTokens.borderDefault)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'DEX P2P · XFG/${state.selectedPair.ticker} · SWAPD ${state.isSwapDaemonConnected ? 'UP' : 'DOWN'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TradingTokens.mono(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            ),
          ),
          const SizedBox(width: TradingTokens.spaceSm),
          Text(
            'UPD ${formatStaleTimestamp(state.lastUpdatedAt)}',
            style: TradingTokens.mono(
              size: TradingTokens.sizeTertiary,
              color: TradingTokens.textTertiary,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _submitOffer(DexState state) async {
    if (!state.isConnected) {
      setState(() => _localError = 'Feed disconnected — order entry disabled');
      return;
    }
    final amountStr = _amountController.text.trim();
    final rateStr = _rateController.text.trim();
    if (amountStr.isEmpty || rateStr.isEmpty) {
      setState(() => _localError = 'Enter both XFG amount and rate');
      return;
    }
    int xfgAtomic;
    int rateNum;
    try {
      xfgAtomic = int.parse(SwapDaemonClient.xfgToAtomic(amountStr));
      rateNum = SwapDaemonClient.counterpartyPerXfgToRateNum(rateStr);
    } catch (error) {
      setState(() => _localError = '$error');
      return;
    }

    setState(() => _localError = null);
    final confirmed = await _requireTypedConfirmation(
      title: 'Post Offer',
      rows: [
        ('SIDE', 'SELL XFG'),
        ('PAIR', 'XFG/${state.selectedPair.ticker}'),
        ('AMOUNT', '$amountStr XFG'),
        ('RATE', '$rateStr ${state.selectedPair.ticker}/XFG'),
        ('LOCK MODE', state.requirePtlc ? 'PTLC ONLY' : state.lastLockType),
      ],
      action: 'POST OFFER',
      destructive: true,
    );
    if (!confirmed || !mounted) return;

    final cubit = context.read<DexCubit>();
    await cubit.submitOffer(xfgAmount: xfgAtomic, rateNum: rateNum);
    if (!mounted) return;
    if (cubit.state.error == null) {
      _amountController.clear();
      _rateController.clear();
    }
  }

  Future<void> _requestSwap(DexState state) async {
    if (!state.isConnected) {
      setState(() => _localError = 'Feed disconnected — order entry disabled');
      return;
    }
    final offer = state.selectedOffer;
    if (offer == null) {
      setState(() => _localError = 'Select a specific offer from Offers first');
      return;
    }
    final amountStr = _amountController.text.trim();
    if (amountStr.isEmpty) {
      setState(() => _localError = 'Enter an XFG amount');
      return;
    }
    int amount;
    try {
      amount = int.parse(SwapDaemonClient.xfgToAtomic(amountStr));
    } catch (error) {
      setState(() => _localError = '$error');
      return;
    }
    if (amount > offer.amount) {
      setState(
        () => _localError = 'Requested XFG amount exceeds selected offer',
      );
      return;
    }
    final isMonero = state.selectedChain == ChainTypeSdk.monero;
    final takerKey = isMonero
        ? _xmrAddressController.text.trim()
        : _takerKeyController.text.trim();
    setState(() => _localError = null);
    final confirmed = await _requireTypedConfirmation(
      title: 'Request Swap',
      rows: [
        ('SIDE', 'FILL OFFER'),
        ('PAIR', offer.pairLabel),
        ('AMOUNT', '$amountStr XFG'),
        ('RATE', offer.rate.toStringAsFixed(6)),
        ('OFFER ID', offer.offerId),
      ],
      action: 'REQUEST SWAP',
    );
    if (!confirmed || !mounted) return;

    await context.read<DexCubit>().requestSwap(
      offer: offer,
      amount: amount,
      takerPubKey: '',
      proofOfFunds: '',
      takerChainKey: takerKey,
    );
    if (!isMonero) _takerKeyController.clear();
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
      builder: (_) => _TypedConfirmDialog(
        title: title,
        rows: rows,
        action: action,
        destructive: destructive,
      ),
    );
    return confirmed == true;
  }

  void _showChainSelector(DexState state) {
    showDialog<void>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (_) => _ChainSelectorDialog(
        selectedPair: state.selectedPair,
        onSelected: (pair) => context.read<DexCubit>().selectPair(pair),
      ),
    );
  }

  Widget _buildErc20Balances(DexState state) {
    final chainKey = _evmChainKey(state.selectedChain);
    if (chainKey == null) return const SizedBox.shrink();
    final tokens = Erc20Registry.forChain(chainKey);
    if (tokens.isEmpty) return const SizedBox.shrink();
    final derived = _deriveEvmAddress(_takerKeyController.text.trim());
    final hasAddr = derived != null && derived.isNotEmpty;
    return Container(
      decoration: BoxDecoration(
        color: TradingTokens.surfaceRaised,
        border: Border.all(color: TradingTokens.borderDefault),
      ),
      padding: const EdgeInsets.all(TradingTokens.spaceSm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'ERC-20 ON ${chainKey.toUpperCase()}',
                style: TradingTokens.label(color: TradingTokens.textSecondary),
              ),
              const Spacer(),
              TradingFocusable(
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const TokenOverviewScreen(),
                  ),
                ),
                tooltip: 'Manage ERC-20 tokens',
                child: Text(
                  'MANAGE →',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    weight: FontWeight.w700,
                    color: TradingTokens.accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: TradingTokens.spaceXs),
          if (!hasAddr)
            Text(
              'Enter your EVM private key above to preview token balances locally.',
              style: TradingTokens.prose(
                size: TradingTokens.sizeTertiary,
                color: TradingTokens.textTertiary,
              ),
            )
          else
            for (final t in tokens)
              _Erc20BalanceTile(chainKey: chainKey, token: t, holder: derived),
        ],
      ),
    );
  }

  String? _evmChainKey(ChainTypeSdk c) {
    switch (c) {
      case ChainTypeSdk.ethereum:
        return 'eth';
      case ChainTypeSdk.arbitrum:
        return 'arb';
      case ChainTypeSdk.base:
        return 'base';
      case ChainTypeSdk.bnb:
        return 'bsc';
      case ChainTypeSdk.polygon:
        return 'poly';
      case ChainTypeSdk.avax:
        return 'avax';
      case ChainTypeSdk.gleec:
        return 'gleec';
      case ChainTypeSdk.robinhood:
        return 'rh';
      case ChainTypeSdk.cro:
        return 'cro';
      case ChainTypeSdk.bob:
        return 'bob';
      case ChainTypeSdk.unichain:
        return 'uni';
      case ChainTypeSdk.plasma:
        return 'xpl';
      case ChainTypeSdk.pulsex:
        return 'pls';
      case ChainTypeSdk.monad:
        return 'monad';
      case ChainTypeSdk.optimism:
        return 'op';
      default:
        return null;
    }
  }

  String? _deriveEvmAddress(String pk) {
    final clean = pk.startsWith('0x') ? pk.substring(2) : pk;
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(clean)) return null;
    try {
      return Web3MultiChainService.deriveAddressFromPrivateKey(pk);
    } catch (_) {
      return null;
    }
  }

  void _showChainInfo() {
    final selected = context.read<DexCubit>().state.selectedPair.ticker;
    final entries = ChainInfo.info.entries.toList()
      ..sort((a, b) {
        if (a.key == selected) return -1;
        if (b.key == selected) return 1;
        final aComingSoon = a.value['wired'] == 'false' ? 1 : 0;
        final bComingSoon = b.value['wired'] == 'false' ? 1 : 0;
        return aComingSoon - bComingSoon;
      });

    showDialog<void>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (ctx) => AlertDialog(
        backgroundColor: TradingTokens.surfaceRaised,
        shape: TradingTokens.sharpShape,
        titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
        actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        title: Text(
          'SWAP CHAINS',
          style: TradingTokens.mono(
            size: TradingTokens.sizePrimary,
            weight: FontWeight.w700,
          ),
        ),
        content: SizedBox(
          width: 440,
          height: 440,
          child: ListView.builder(
            itemCount: entries.length,
            itemBuilder: (_, idx) {
              final e = entries[idx];
              final info = e.value;
              final isSelected = e.key == selected;
              final comingSoon = info['wired'] == 'false';
              return Container(
                margin: const EdgeInsets.only(bottom: TradingTokens.spaceXs),
                padding: const EdgeInsets.all(TradingTokens.spaceSm),
                decoration: BoxDecoration(
                  color: isSelected
                      ? TradingTokens.surfaceActive
                      : TradingTokens.surfacePanel,
                  border: Border.all(
                    color: isSelected
                        ? TradingTokens.accent
                        : TradingTokens.borderDefault,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '${e.key} — ${ChainInfo.names[e.key] ?? e.key}',
                          style: TradingTokens.mono(
                            size: TradingTokens.sizeSecondary,
                            weight: FontWeight.w700,
                            color: isSelected
                                ? TradingTokens.accent
                                : TradingTokens.textPrimary,
                          ),
                        ),
                        const Spacer(),
                        if (comingSoon)
                          TradingStatusBadge(
                            label: 'STAGED',
                            color: TradingTokens.textTertiary,
                          )
                        else if (isSelected)
                          const TradingStatusBadge(
                            label: 'ACTIVE',
                            color: TradingTokens.accent,
                          ),
                      ],
                    ),
                    if (!comingSoon) ...[
                      const SizedBox(height: TradingTokens.spaceXs),
                      _infoRow('CONNECT', info['connect'] ?? '—'),
                      _infoRow('LOCK', info['htlc'] ?? '—'),
                      _infoRow('SETUP', info['user'] ?? '—'),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx),
            style: TradingTokens.outlineButton(),
            child: const Text('CLOSE (ESC)'),
          ),
        ],
      ),
    );
  }

  void _showPtlcGuide() {
    showDialog<void>(
      context: context,
      barrierColor: TradingTokens.surfaceOverlay,
      builder: (ctx) => AlertDialog(
        backgroundColor: TradingTokens.surfaceRaised,
        shape: TradingTokens.sharpShape,
        titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
        actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        title: Text(
          'PTLC — POINT LOCKS',
          style: TradingTokens.mono(
            size: TradingTokens.sizePrimary,
            weight: FontWeight.w700,
          ),
        ),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _ptlcBullet(
                'PTLC',
                'Point T=t·G, sig s\'=k+e·sk+t, extract t=s\'-s. Per-hop T_i decorrelated.',
                TradingTokens.positive,
              ),
              _ptlcBullet(
                'BRIDGE',
                'XFG PTLC + CTR HTLC H(t) + DLEQ Q=t·escrowPub. Default cross-chain mode.',
                TradingTokens.accent,
              ),
              _ptlcBullet(
                'HTLC',
                'Legacy hash lock only. Linkable.',
                TradingTokens.textSecondary,
              ),
              const SizedBox(height: TradingTokens.spaceSm),
              Text(
                'Require PTLC ON aborts if a chain cannot run native PTLC. Leave OFF for BRIDGE.',
                style: TradingTokens.prose(size: TradingTokens.sizeTertiary),
              ),
              const SizedBox(height: TradingTokens.spaceSm),
              TradingFocusable(
                onTap: () => launchUrl(
                  Uri.parse(
                    'https://github.com/usexfg/fuego-suite/blob/master/docs/PTLC_USER_WALKTHROUGH.md',
                  ),
                ),
                tooltip: 'Open PTLC walkthrough in browser',
                child: Text(
                  'OPEN WALKTHROUGH →',
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeSecondary,
                    weight: FontWeight.w700,
                    color: TradingTokens.accent,
                    decoration: TextDecoration.underline,
                    decorationColor: TradingTokens.accent,
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx),
            style: TradingTokens.outlineButton(),
            child: const Text('CLOSE (ESC)'),
          ),
        ],
      ),
    );
  }

  Widget _ptlcBullet(String label, String text, Color color) => Padding(
    padding: const EdgeInsets.only(bottom: TradingTokens.spaceSm),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TradingStatusBadge(label: label, color: color),
        const SizedBox(width: TradingTokens.spaceSm),
        Expanded(
          child: Text(
            text,
            style: TradingTokens.prose(size: TradingTokens.sizeSecondary),
          ),
        ),
      ],
    ),
  );
}

class _TypedConfirmDialog extends StatefulWidget {
  const _TypedConfirmDialog({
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
  State<_TypedConfirmDialog> createState() => _TypedConfirmDialogState();
}

class _TypedConfirmDialogState extends State<_TypedConfirmDialog> {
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
                  SizedBox(width: 100, child: Text(k, style: TradingTokens.label())),
                  Expanded(
                    child: SelectableText(
                      v,
                      textAlign: TextAlign.right,
                      style: TradingTokens.mono(
                        size: TradingTokens.sizeSecondary,
                        color: TradingTokens.textPrimary,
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

class _ChainSelectorDialog extends StatefulWidget {
  const _ChainSelectorDialog({
    required this.selectedPair,
    required this.onSelected,
  });

  final SwapPairSdk selectedPair;
  final ValueChanged<SwapPairSdk> onSelected;

  @override
  State<_ChainSelectorDialog> createState() => _ChainSelectorDialogState();
}

class _ChainSelectorDialogState extends State<_ChainSelectorDialog> {
  final _searchController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final pairs = SwapPairSdk.values.where((pair) {
      if (query.isEmpty) return true;
      final ticker = pair.ticker.toLowerCase();
      final name = (ChainInfo.names[pair.ticker] ?? '').toLowerCase();
      return ticker.contains(query) || name.contains(query);
    }).toList();

    return AlertDialog(
      backgroundColor: TradingTokens.surfaceRaised,
      shape: TradingTokens.sharpShape,
      titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      contentPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      title: Row(
        children: [
          Text(
            'SELECT PAIR',
            style: TradingTokens.mono(
              size: TradingTokens.sizeStandard,
              weight: FontWeight.w700,
            ),
          ),
          const Spacer(),
          Text('${pairs.length} PAIRS', style: TradingTokens.label()),
        ],
      ),
      content: SizedBox(
        width: 380,
        height: 400,
        child: Column(
          children: [
            TextField(
              controller: _searchController,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              style: TradingTokens.mono(size: TradingTokens.sizeStandard),
              decoration: TradingTokens.inputDecoration(
                hintText: 'Filter symbol or chain (e.g. BTC, ETH)...',
              ),
            ),
            const SizedBox(height: TradingTokens.spaceSm),
            Expanded(
              child: ListView.builder(
                itemCount: pairs.length,
                itemExtent: 36,
                itemBuilder: (_, i) {
                  final pair = pairs[i];
                  final ticker = pair.ticker;
                  final name = ChainInfo.names[ticker] ?? ticker;
                  final type = ChainInfo.info[ticker]?['type'] ?? '';
                  final isPtlc = ChainInfo.isPtlcSupported(ticker);
                  final isSelected = pair == widget.selectedPair;
                  return TradingFocusable(
                    onTap: () {
                      Navigator.pop(context);
                      widget.onSelected(pair);
                    },
                    selected: isSelected,
                    selectedColor: TradingTokens.surfaceActive,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: TradingTokens.spaceSm,
                      ),
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(color: TradingTokens.borderSubtle),
                        ),
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 64,
                            child: Text(
                              'XFG/$ticker',
                              style: TradingTokens.mono(
                                size: TradingTokens.sizeSecondary,
                                weight: FontWeight.w700,
                                color: isSelected
                                    ? TradingTokens.accent
                                    : TradingTokens.textPrimary,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TradingTokens.prose(
                                size: TradingTokens.sizeSecondary,
                              ),
                            ),
                          ),
                          if (type.isNotEmpty) ...[
                            Text(
                              type.toUpperCase(),
                              style: TradingTokens.label(),
                            ),
                            const SizedBox(width: TradingTokens.spaceXs),
                          ],
                          TradingStatusBadge(
                            label: isPtlc ? 'PTLC' : 'BRIDGE',
                            color: isPtlc
                                ? TradingTokens.accent
                                : TradingTokens.textTertiary,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          style: TradingTokens.outlineButton(),
          child: const Text('CLOSE (ESC)'),
        ),
      ],
    );
  }
}

class _Erc20BalanceTile extends StatefulWidget {
  final String chainKey;
  final Erc20Token token;
  final String holder;

  const _Erc20BalanceTile({
    required this.chainKey,
    required this.token,
    required this.holder,
  });

  @override
  State<_Erc20BalanceTile> createState() => _Erc20BalanceTileState();
}

class _Erc20BalanceTileState extends State<_Erc20BalanceTile> {
  late Future<String> _future;
  Web3MultiChainService? _w3;

  @override
  void initState() {
    super.initState();
    _w3 = Web3MultiChainService();
    _future = _load();
  }

  Future<String> _load() async {
    try {
      final raw = await _w3!.getErc20Balance(
        holderAddress: widget.holder,
        tokenAddress: widget.token.address,
        chain: widget.chainKey,
      );
      int dec = widget.token.decimals;
      try {
        dec = await _w3!.getErc20Decimals(
          tokenAddress: widget.token.address,
          chain: widget.chainKey,
        );
      } catch (_) {}
      return Erc20Amount.fromBaseUnits(raw, dec);
    } catch (_) {
      return '—';
    }
  }

  @override
  void didUpdateWidget(covariant _Erc20BalanceTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.holder != widget.holder ||
        oldWidget.token != widget.token ||
        oldWidget.chainKey != widget.chainKey) {
      _future = _load();
    }
  }

  @override
  void dispose() {
    _w3?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String>(
      future: _future,
      builder: (context, snap) {
        final isLoading = snap.connectionState == ConnectionState.waiting;
        final bal = isLoading ? '...' : (snap.data ?? '—');
        return Container(
          height: TradingTokens.rowHeight,
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: TradingTokens.borderSubtle),
            ),
          ),
          child: Row(
            children: [
              Text(
                widget.token.symbol,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeSecondary,
                  weight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: TradingTokens.spaceSm),
              Expanded(
                child: SelectableText(
                  widget.token.address,
                  maxLines: 1,
                  style: TradingTokens.mono(
                    size: TradingTokens.sizeTertiary,
                    color: TradingTokens.textTertiary,
                  ),
                ),
              ),
              const SizedBox(width: TradingTokens.spaceSm),
              Text(
                bal,
                textAlign: TextAlign.right,
                style: TradingTokens.mono(
                  size: TradingTokens.sizeSecondary,
                  weight: FontWeight.w600,
                  color: isLoading
                      ? TradingTokens.textTertiary
                      : TradingTokens.textPrimary,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
